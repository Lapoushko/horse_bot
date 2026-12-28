import 'dart:async';
import 'dart:convert';

import 'package:commands_impl/commands_impl.dart';
import 'package:connection_api/connection_api.dart';
import 'package:connection_impl/connection_impl.dart';
import 'package:database/database.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:navigation/navigation.dart';
import 'package:profiles_api/profiles_api.dart';
import 'package:profiles_impl/profiles_impl.dart';

import 'reply_audio.dart';
import 'toy_volume_control.dart';
import 'wifi_setup_page.dart';
import 'profile_voice_settings.dart';
import 'phrase_input.dart';
import 'phrase_resolver.dart';
import 'phrase_server_view.dart';
import 'site_commands.dart';
import 'site_page.dart';
part 'site_flow.dart';

class ToyHome extends StatefulWidget {
  const ToyHome({
    super.key,
    required this.repository,
    required this.serverStorage,
    required this.requestPhrase,
    required this.signIn,
    required this.createBle,
  });

  final ToyProfilesRepository repository;
  final ProfileDatabase serverStorage;
  final PhraseRequest requestPhrase;
  final CloudLogin signIn;
  final BleConnectionViewModel Function() createBle;

  @override
  State<ToyHome> createState() => _ToyHomeState();
}

class _ToyHomeState extends State<ToyHome> {
  late final ToyProfilesViewModel _viewModel;
  late final _ble = widget.createBle();
  final _phrase = PhraseInput();
  SiteRegistry? _registry;
  (BleMicrophone, SiteRegistry, int)? _registered, _registering;
  bool _phoneBusy = false, _runningSite = false;
  final _wifi = WifiReceiveViewModel(const UdpWifiReceiver());

  bool _loadingServerAddress = true;
  bool _savingServerAddress = false;
  Uri? _serverEndpoint;
  CloudSession? _session;
  PairingState? _pairingState;
  String? _pairingStatus;
  StreamSubscription<MicRecording>? _audioSubscription;
  BleMicrophone? _listenedMicrophone;
  static const _secrets = MethodChannel('esp32toy/owner_keys');
  MicRecording? _pendingRecording;
  bool _sendingRecording = false;
  set _recordingStatus(String? message) {
    if (message == null || !mounted || message.startsWith('Отправляю')) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    });
  }

  Uri? get _effectiveEndpoint =>
      _serverEndpoint ?? CloudPhraseResolver.defaultEndpoint;
  ToySection _section = ToySection.settings;
  int _commandsVisit = 0;

  @override
  void initState() {
    super.initState();
    _viewModel = ToyProfilesViewModel(widget.repository)..load();
    _loadServerAddress();
    unawaited(_prepareVoice());

    _ble.addListener(_listenForBoardRecordings);
    _wifi.addListener(_listenForBoardRecordings);
    _wifi.addListener(_showWifiCommands);
  }

  Future<void> _prepareVoice() async {
    try {
      await const MethodChannel(
        'esp32toy/speech',
      ).invokeMethod<void>('prepare');
    } on MissingPluginException {
      // The platform has no native speech preparation.
    } on PlatformException {
      // Synthesis can retry when a response arrives.
    }
  }

  @override
  void dispose() {
    _registry?.revoke();
    _phrase.dispose();
    unawaited(_audioSubscription?.cancel());
    _ble.dispose();
    _wifi.dispose();
    _viewModel.dispose();
    super.dispose();
  }

  Future<bool> _showSaveResult(Future<bool> save) async {
    final saved = await save;
    if (!saved && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Не удалось сохранить. Попробуйте ещё раз.'),
        ),
      );
    }
    return saved;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      actions: [
        if (_section == ToySection.connection)
          IconButton(
            tooltip: 'Диагностика звука',
            icon: const Icon(Icons.monitor_heart_outlined),
            onPressed: () {
              showDialog<void>(
                context: context,
                builder:
                    (ctx) => AlertDialog(
                      title: const Text('Диагностика звука'),
                      content: SingleChildScrollView(
                        child: ListenableBuilder(
                          listenable: Listenable.merge([_wifi, _ble]),
                          builder: (_, child) {
                            final mic = _activeMic;
                            return Text(
                              mic == null
                                  ? 'Нет подключения'
                                  : mic.metrics.isEmpty
                                  ? (mic.udp
                                      ? 'UDP готов'
                                      : mic.wifi
                                      ? 'TCP готов'
                                      : 'BLE готов')
                                  : 'Время от TURN, если не указано иначе\n${mic.diagnostics}',
                            );
                          },
                        ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('Закрыть'),
                        ),
                      ],
                    ),
              );
            },
          ),
      ],
      title: const Text(
        'Игрушка ESP32',
        style: TextStyle(fontWeight: FontWeight.w700),
      ),
    ),
    body: ListenableBuilder(
      listenable: Listenable.merge([_viewModel, _wifi, _ble, _phrase]),
      builder:
          (context, _) => switch (_viewModel.loadState) {
            ProfilesLoadState.loading => const Center(
              child: CircularProgressIndicator(),
            ),
            ProfilesLoadState.failed => Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('Не удалось загрузить профили.'),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: _viewModel.load,
                    child: const Text('Повторить'),
                  ),
                ],
              ),
            ),
            ProfilesLoadState.ready => _buildProfile(context),
          },
    ),
    bottomNavigationBar: ToyNavigationBar(
      section: _section,
      onSelected: (section) {
        if (section != ToySection.commands) _phrase.cancelVoice();
        setState(() => _section = section);
      },
    ),
  );

  BleMicrophone? _wifiOpened;
  void _showWifiCommands() {
    if (!_wifi.hasBoard) {
      _wifiOpened = null;
      return;
    }
    if (identical(_wifiOpened, _wifi.microphone)) {
      return;
    }
    _wifiOpened = _wifi.microphone;
    if (mounted && _section == ToySection.connection) {
      setState(() {
        _section = ToySection.commands;
        _commandsVisit++;
      });
    }
  }

  BleMicrophone? get _activeMic => _wifi.microphone ?? _ble.microphone;
  void _listenForBoardRecordings() {
    _scheduleSites();
    final mic = _activeMic;
    if (identical(mic, _listenedMicrophone)) return;
    _pendingRecording = null;
    _listenedMicrophone = mic;
    unawaited(_audioSubscription?.cancel());
    _audioSubscription = mic?.micRecordings.listen((recording) {
      if (!mounted ||
          !identical(mic, _activeMic) ||
          !(mic.wifi
              ? _wifi.hasBoard
              : _hasBluetoothBoard(_viewModel.selectedProfile))) {
        return;
      }
      setState(() {
        _pendingRecording = recording;
        _recordingStatus = null;
      });
      if (mic.voiceAvailable && !mic.dialog) {
        setState(() => _pendingRecording = null);
      } else {
        unawaited(_uploadRecording());
      }
    });
  }

  Future<void> _uploadRecording() async {
    final recording = _pendingRecording;
    final endpoint = _effectiveEndpoint;
    if (recording == null || _sendingRecording || _savingServerAddress) {
      return;
    }
    if (endpoint == null || _session?.isActiveFor(endpoint) != true) {
      setState(
        () =>
            _recordingStatus =
                'Запись получена. Войди на сервер, чтобы отправить её.',
      );
      return;
    }
    setState(() {
      _sendingRecording = true;
      _recordingStatus = 'Отправляю запись ESP32 на сервер…';
    });
    final mic = _activeMic;
    final generation = recording.generation;
    if (mic?.v2 == true && generation != mic?.replyGeneration) {
      setState(() {
        _pendingRecording = null;
        _sendingRecording = false;
        _recordingStatus = 'Запись отменена.';
      });
      return;
    }
    final source = _viewModel.selectedProfile;
    final dialog = mic?.dialog == true;
    Future<void> stopWaiting() async {
      if (mic != null && identical(mic, _activeMic)) {
        await mic.stopVoice(generation: generation);
      }
    }

    try {
      final server = Stopwatch()..start();
      mic?.mark('Запрос на сервер');
      final reply = await CloudPhraseResolver.recognizeRecording(
        _viewModel.selectedProfile.id,
        recording.pcm,
        endpoint,
        _session,
        matchesSite:
            _registry?.entries.isNotEmpty == true && mic?.sites != null
                ? (text) =>
                    _registry?.cards.any((c) => c.matches(text)) ?? false
                : null,
        mark: (s) {
          if (mic?.replyGeneration == generation) mic?.mark(s);
        },
        metric: (k, v) {
          if (mic?.replyGeneration == generation) mic?.metrics[k] = v;
        },
      );
      if (!mounted || !identical(_pendingRecording, recording)) return;
      if (dialog &&
          (!identical(mic, _activeMic) || mic?.replyGeneration != generation)) {
        setState(() {
          _pendingRecording = null;
          _recordingStatus = 'Ответ для отменённой записи пропущен.';
        });
        return;
      }
      setState(() {
        _pendingRecording = null;
        _recordingStatus = null;
      });
      mic?.metrics['Сервер с сетью'] = '${server.elapsedMilliseconds} мс';
      if (_viewModel.selectedProfile != source) {
        await stopWaiting();
        return;
      }
      if (mic?.sites != null &&
          reply.transcript != null &&
          await _trySite(reply.transcript!, generation: generation)) {
        return;
      }
      if (!mounted || mic != _activeMic || generation != mic?.replyGeneration) {
        return;
      }
      await _perform(
        reply,
        source,
        source.preferredTransport == ToyTransport.bluetooth,
        generation: generation,
      );
    } on CloudLoginRequired {
      await stopWaiting();
      if (!mounted) return;
      setState(() {
        _session = null;
        _recordingStatus =
            'Сеанс завершён. Войди на сервер для отправки записи.';
      });
    } on FormatException catch (error) {
      if (mic?.replyGeneration == generation) {
        mic?.metrics['Ошибка'] = error.message;
      }
      await stopWaiting();
      if (mounted) setState(() => _recordingStatus = error.message);
    } catch (_) {
      await stopWaiting();
      if (mounted) {
        setState(() => _recordingStatus = 'Не удалось отправить запись ESP32.');
      }
    } finally {
      if (mounted) {
        setState(() => _sendingRecording = false);
        if (_pendingRecording != null &&
            !identical(_pendingRecording, recording)) {
          unawaited(_uploadRecording());
        }
      }
    }
  }

  bool _hasBluetoothBoard(ToyProfile profile) =>
      _ble.hasBoard && profile.bluetoothDevice?.id == _ble.device?.id;

  bool _wantSetup = false;
  bool _openingSetup = false;

  Future<void> _setupWifi(ToyProfile profile) async {
    if (_openingSetup) return;
    if (_activeMic?.busy == true ||
        _activeMic?.turn != null ||
        _activeMic?.stage == DialogStage.recording ||
        _wifi.isStarting) {
      _recordingStatus =
          'Дождитесь окончания подключения или голосового запроса.';
      return;
    }
    if (profile.preferredTransport != ToyTransport.bluetooth) {
      if (!await _changeTransport(ToyTransport.bluetooth) || !mounted) return;
    }
    if (!_hasBluetoothBoard(_viewModel.selectedProfile)) {
      _wantSetup = true;
      final device = profile.bluetoothDevice;
      if (device != null) {
        await _connectBluetooth(_viewModel.selectedProfile, device);
      } else {
        _recordingStatus =
            'Выберите игрушку в списке Bluetooth для настройки Wi-Fi.';
        await _ble.startScan();
      }
      return;
    }
    final mic = _ble.microphone;
    if (mic == null) return;
    await mic.initialAuth;
    if (!mounted || !identical(mic, _ble.microphone)) return;
    if (!mic.armed) await mic.enable();
    if (!mounted || !identical(mic, _ble.microphone)) return;
    final net = mic.networks;
    if (_openingSetup) return;
    if (net == null) {
      _recordingStatus =
          mic.armed ? 'Для настройки нужна прошивка с NET=1.' : mic.status;
      return;
    }
    _wantSetup = false;
    _openingSetup = true;
    final connected = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => WifiSetupPage(net)),
    );
    _openingSetup = false;
    if (!mounted || connected != true || !identical(mic, _ble.microphone)) {
      return;
    }
    if (mic.busy || mic.turn != null || mic.stage == DialogStage.recording) {
      _recordingStatus =
          'Сеть сохранена. Перейду на Wi-Fi после окончания диалога.';
      while (mic.busy ||
          mic.turn != null ||
          mic.stage == DialogStage.recording) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (!mounted ||
            !identical(mic, _ble.microphone) ||
            _openingSetup ||
            _viewModel.selectedProfile.id != profile.id) {
          return;
        }
      }
    }
    if (await _changeTransport(ToyTransport.wifi) && mounted) {
      _recordingStatus =
          'Ищу игрушку по Wi-Fi. Подключите телефон к той же сети.';
      await _wifi.start();
    }
  }

  Future<void> _connectBluetooth(ToyProfile profile, ToyDevice device) async {
    setState(() {
      _pairingState = PairingState.connecting;
      _pairingStatus = null;
    });
    if (!await _ble.connect(device) || !mounted || !_ble.hasBoard) {
      if (mounted) {
        setState(() => _pairingState = PairingState.error);
      }
      return;
    }
    final current = _viewModel.selectedProfile;
    if (current.id != profile.id) {
      return;
    }
    if (current.bluetoothDevice?.id != device.id) {
      final saved = await _showSaveResult(_viewModel.bindBluetooth(device));
      if (!mounted) return;
      if (!saved) {
        _ble.disconnect();
        return;
      }
    }
    if (!_hasBluetoothBoard(_viewModel.selectedProfile)) return;
    final local = _ble.microphone;
    if (local != null) {
      await local.initialAuth;
      if (!mounted || !identical(local, _ble.microphone)) return;
      if (!local.armed) await local.enable();
      if (!mounted || !identical(local, _ble.microphone) || !local.armed) {
        return;
      }
      if (_wantSetup) {
        await _setupWifi(_viewModel.selectedProfile);
        return;
      }
      if (local.networks != null &&
          (local.firstPair || profile.bluetoothDevice?.id != device.id)) {
        final setup = await showDialog<bool>(
          context: context,
          builder:
              (ctx) => AlertDialog(
                title: const Text('Настроить Wi-Fi игрушки?'),
                content: const Text(
                  'Выберите сеть 2,4 ГГц через Bluetooth. Это можно сделать и позже в разделе «Связь».',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Позже'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('Настроить'),
                  ),
                ],
              ),
        );
        if (!mounted || !identical(local, _ble.microphone)) return;
        if (setup == true) {
          await _setupWifi(_viewModel.selectedProfile);
          return;
        }
      }
    }
    if (_session == null && _ble.microphone != null) {
      await _pairToy();
      if (!mounted || _session == null) return;
    }
    setState(() {
      _section = ToySection.commands;
      _commandsVisit++;
    });
  }

  Future<void> _pairToy() async {
    final mic = _ble.microphone, endpoint = _effectiveEndpoint;
    if (mic == null ||
        endpoint == null ||
        !CloudPhraseResolver.supportsLogin(endpoint)) {
      return;
    }
    if (const {
      PairingState.readingDeviceId,
      PairingState.waitingButton,
      PairingState.verifying,
    }.contains(_pairingState)) {
      return;
    }
    try {
      final session = await PairingRepository().pair(
        endpoint,
        (command, matches, timeout) =>
            mic.exchangeCloud(command, matches, timeout: timeout),
        (state) {
          if (mounted) {
            setState(() {
              _pairingState = state;
              _pairingStatus = null;
            });
          }
        },
        () =>
            mounted &&
            identical(_ble.microphone, mic) &&
            endpoint == _effectiveEndpoint,
      );
      if (!mounted || endpoint != _effectiveEndpoint) {
        return;
      }
      setState(() {
        _session = session;
        _pairingState = PairingState.paired;
      });
      unawaited(_uploadRecording());
    } on TimeoutException {
      if (mounted) {
        setState(() => _pairingState = PairingState.timeout);
      }
    } on FormatException catch (error) {
      if (mounted) {
        setState(() {
          _pairingState = PairingState.error;
          _pairingStatus = error.message;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _pairingState = PairingState.error);
      }
    }
  }

  Future<bool> _changeTransport(ToyTransport transport) async {
    if (transport == ToyTransport.wifi) {
      _wantSetup = false;
      await _ble.microphone?.release();
      if (!mounted) {
        return false;
      }
      _ble.disconnect();
    } else {
      await _wifi.release();
    }
    if (!mounted) {
      return false;
    }
    return _showSaveResult(_viewModel.changeTransport(transport));
  }

  Future<void> _loadServerAddress() async {
    Uri? endpoint;
    try {
      final stored = await widget.serverStorage.readServerAddress();
      if (stored != null) {
        endpoint = CloudPhraseResolver.parseServerAddress(stored);
      }
    } catch (error) {
      debugPrint('Could not load phrase server address: $error');
    }
    if (!mounted) return;
    setState(() => _serverEndpoint = endpoint);
    final address = _effectiveEndpoint;
    if (address != null) await _restoreServerLogin(address);
    if (!mounted) return;
    setState(() => _loadingServerAddress = false);
    unawaited(_uploadRecording());
  }

  Map<String, String> _serverKey(Uri endpoint) => {
    'id': 'server@${endpoint.origin}',
  };

  Future<void> _restoreServerLogin(Uri endpoint) async {
    if (!CloudPhraseResolver.supportsLogin(endpoint)) return;
    try {
      final paired = await TokenRepository().restore(endpoint);
      if (paired != null && mounted && _effectiveEndpoint == endpoint) {
        setState(() {
          _session = paired;
          _pairingState = PairingState.paired;
        });
        return;
      }
      final saved = await _secrets.invokeMethod<String>(
        'read',
        _serverKey(endpoint),
      );
      if (saved == null || !mounted || _effectiveEndpoint != endpoint) return;
      final fields = jsonDecode(saved);
      if (fields is! List ||
          fields.length != 2 ||
          fields[0] is! String ||
          fields[1] is! String) {
        return;
      }
      final session = await widget.signIn(
        endpoint,
        fields[0] as String,
        fields[1] as String,
      );
      if (mounted && _effectiveEndpoint == endpoint) {
        setState(() => _session = session);
      }
    } on MissingPluginException {
      return;
    } catch (_) {
      if (mounted) {
        _phrase.showMessage(
          'Автоматический вход не удался. Войди на сервер вручную.',
        );
      }
    }
  }

  Future<void> _forgetServerLogin(Uri endpoint) async {
    setState(() {
      _savingServerAddress = true;
      _session = null;
    });
    try {
      await TokenRepository().clear(endpoint);
      await _secrets.invokeMethod<void>('delete', _serverKey(endpoint));
      if (mounted) _phrase.showMessage(null);
    } catch (_) {
      if (mounted) {
        _phrase.showMessage('Не удалось удалить сохранённые данные входа.');
      }
    } finally {
      if (mounted) setState(() => _savingServerAddress = false);
    }
  }

  Future<bool> _showServerLogin(Uri endpoint) async {
    final session = await showDialog<CloudSession>(
      context: context,
      builder:
          (context) => PhraseServerLoginDialog(
            endpoint: endpoint,
            signIn: (address, username, password) async {
              final session = await widget.signIn(address, username, password);
              try {
                await _secrets.invokeMethod<void>('write', {
                  ..._serverKey(address),
                  'key': jsonEncode([username, password]),
                });
              } on MissingPluginException {
                // Unit tests do not have a platform credential store.
              } catch (_) {
                if (mounted) {
                  ScaffoldMessenger.of(this.context).showSnackBar(
                    const SnackBar(
                      content: Text(
                        'Вход выполнен. Сохранить данные входа не удалось.',
                      ),
                    ),
                  );
                }
              }
              return session;
            },
          ),
    );
    if (!mounted || session == null || _effectiveEndpoint != endpoint) {
      return false;
    }
    setState(() => _session = session);
    return true;
  }

  Future<void> _perform(
    CloudPhraseReply reply,
    ToyProfile profile,
    bool useBle, {
    int? generation,
  }) async {
    final mic = _activeMic;
    final steps = reply.plan?.steps ?? [];
    if (mic != null && mic.v2) {
      if (generation == null || generation != mic.replyGeneration) {
        return;
      }
      final plan =
          reply.voiceSteps ??
          [
            for (final step in steps) [for (final action in step) action.name],
          ];
      final clips = <Uint8List>[];
      if (reply.voiceWav != null || reply.spokenText != null) {
        mic.generating();
        final synthesis = Stopwatch()..start();
        final wav = await replyAudio(
          reply.voiceWav,
          reply.spokenText,
          voice: profile.systemVoice,
        );
        if (mic.replyGeneration != generation) return;
        mic.metrics[reply.voiceWav == null
                ? 'Синтез на телефоне'
                : 'Подготовка WAV'] =
            '${synthesis.elapsedMilliseconds} мс';
        if (reply.voiceSteps == null && plan.isNotEmpty) {
          plan.add(['say']);
        }
        final count =
            plan.isEmpty ? 1 : plan.where((s) => s.contains('say')).length;
        clips.addAll(List.filled(count, wav));
      }
      if (!mounted ||
          !identical(mic, _activeMic) ||
          generation != mic.replyGeneration) {
        return;
      }
      if (clips.isNotEmpty) mic.mark('WAV готов');
      await mic.perform(generation, plan, clips);
      return;
    }
    final split = reply.speechAfter ?? steps.length;
    bool current() =>
        mounted &&
        _viewModel.selectedProfile.id == profile.id &&
        _viewModel.selectedProfile.preferredTransport ==
            profile.preferredTransport &&
        (useBle ? _hasBluetoothBoard(profile) : _wifi.hasBoard) &&
        (mic == null || identical(mic, _activeMic));
    Future<bool> move(int start, int end) async {
      if (start == end) {
        return true;
      }
      if (!current() || _ble.isRunningPlan || _wifi.isRunningPlan) {
        return false;
      }
      final block = [
        for (final step in steps.sublist(start, end))
          [for (final action in step) action.name],
      ];
      if (useBle) {
        _ble.runPlan(reply.plan!.phrase, block);
        return _ble.planCompletion;
      }
      _wifi.runPlan(reply.plan!.phrase, block);
      return _wifi.planCompletion;
    }

    final speak = reply.voiceWav != null || reply.spokenText != null;
    if (generation != null && (split > 0 || !speak)) {
      await mic?.stopVoice(generation: generation);
      generation = null;
    }
    final revision = mic?.replyGeneration;
    if (!await move(0, split) || !speak || !mounted) {
      return;
    }
    if (mic == null || !mic.voiceAvailable) {
      throw const FormatException(
        'Для речи ESP32 нужны привязанный Bluetooth и общая сеть Wi-Fi.',
      );
    }
    try {
      final wav = await replyAudio(
        reply.voiceWav,
        reply.spokenText,
        voice: profile.systemVoice,
      );
      if (!current() || revision != mic.replyGeneration) {
        return;
      }
      if (!await mic.playAndWait(wav, generation: generation)) {
        throw const FormatException(
          'Нет подтверждения окончания речи ESP32. Оставшиеся шаги остановлены.',
        );
      }
      if (current()) {
        await move(split, steps.length);
      }
    } on FormatException {
      if (generation != null) {
        await mic.stopVoice(generation: generation);
      }
      rethrow;
    }
  }

  Widget _buildProfile(BuildContext context) {
    final profile = _viewModel.selectedProfile;
    final registry = _registryFor(profile);
    final saving = _viewModel.isSaving;
    final useBle = profile.preferredTransport == ToyTransport.bluetooth;
    _wifi.rememberedName = profile.bluetoothDevice?.name;
    _wifi.rememberedId = profile.bluetoothDevice?.id;
    final mic = _activeMic;
    final endpoint = _effectiveEndpoint;
    final signedIn =
        endpoint != null && _session?.isActiveFor(endpoint) == true;
    final serverBusy =
        _loadingServerAddress || _savingServerAddress || _sendingRecording;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 680),
        child: ListView(
          key: PageStorageKey(
            _section == ToySection.commands
                ? (_section, _commandsVisit)
                : _section,
          ),
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
          children: [
            if (_section == ToySection.settings) ...[
              ProfileSelector(
                profiles: _viewModel.profiles,
                selected: _viewModel.selectedIndex,
                onSelected:
                    saving || _sendingRecording
                        ? null
                        : (index) {
                          if (index == _viewModel.selectedIndex) return;
                          _phrase.showMessage(null);
                          _pendingRecording = null;
                          _recordingStatus = null;
                          _ble.disconnect();
                          _wantSetup = false;
                          _wifi.stop();
                          _viewModel.selectProfile(index);
                        },
              ),
              const SizedBox(height: 24),
            ],
            Text(
              _section.title,
              style: Theme.of(
                context,
              ).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 14),
            switch (_section) {
              ToySection.settings => ProfileVoiceSettings(
                key: ValueKey((profile.id, _effectiveEndpoint, _session)),
                profile: profile,
                endpoint: _effectiveEndpoint,
                session: _session,
                saving: saving,
                saveStyle:
                    (style) => _showSaveResult(_viewModel.changeStyle(style)),
                saveVoice:
                    (voice) => _showSaveResult(_viewModel.changeVoice(voice)),
                saveSystemVoice:
                    (voice) =>
                        _showSaveResult(_viewModel.changeSystemVoice(voice)),
              ),
              ToySection.commands => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (mic != null && mic.armed)
                    ToyVolumeControl(mic.speaker, compact: true),
                  if (endpoint != null &&
                      CloudPhraseResolver.supportsLogin(endpoint))
                    TextButton(
                      onPressed:
                          serverBusy
                              ? null
                              : () async {
                                if (signedIn) {
                                  await _forgetServerLogin(endpoint);
                                } else if (await _showServerLogin(endpoint) &&
                                    mounted) {
                                  _phrase.showMessage(
                                    'Вход на сервер выполнен.',
                                  );
                                  unawaited(_uploadRecording());
                                }
                              },
                      child: Text(
                        signedIn
                            ? 'Выйти из аккаунта сервера'
                            : 'Войти на сервер',
                      ),
                    ),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.tonalIcon(
                          icon: const Icon(Icons.public),
                          label: const Text('Команды сайтов'),
                          onPressed:
                              () => Navigator.push<void>(
                                context,
                                MaterialPageRoute(
                                  builder:
                                      (_) => ListenableBuilder(
                                        listenable: Listenable.merge([
                                          _wifi,
                                          _ble,
                                        ]),
                                        builder:
                                            (_, child) => SitePage(
                                              registry,
                                              (card) => _runSite(card),
                                              supported:
                                                  _activeMic?.sites != null &&
                                                  _activeMic?.armed == true,
                                            ),
                                      ),
                                ),
                              ),
                        ),
                      ),
                      IconButton(
                        tooltip:
                            _phrase.listening
                                ? 'Завершить запись'
                                : 'Сказать команду',
                        icon: Icon(
                          _phrase.listening ? Icons.stop_circle : Icons.mic,
                        ),
                        onPressed:
                            _phrase.stopping
                                ? null
                                : () {
                                  if (_phrase.listening) {
                                    unawaited(
                                      _phrase.stopVoice(submit: _phonePhrase),
                                    );
                                  } else {
                                    unawaited(_phrase.startVoice());
                                  }
                                },
                      ),
                    ],
                  ),
                  TextField(
                    controller: _phrase.text,
                    enabled: !_phrase.listening,
                    onSubmitted: (_) => _phonePhrase(),
                    decoration: InputDecoration(
                      labelText: 'Фраза для игрушки',
                      suffixIcon: IconButton(
                        tooltip: 'Отправить фразу',
                        icon: const Icon(Icons.send),
                        onPressed: _phonePhrase,
                      ),
                    ),
                  ),
                  if (_phrase.message case final message?) Text(message),
                  const SizedBox(height: 12),
                  ToyCommandsView(
                    commands: profile.commands,
                    onDelete:
                        saving
                            ? null
                            : (command) => _showSaveResult(
                              _viewModel.deleteCommand(profile.id, command),
                            ),
                    onSave:
                        saving
                            ? null
                            : (original, command) => _showSaveResult(
                              _viewModel.saveCommand(
                                profile.id,
                                command,
                                original: original,
                              ),
                            ),
                  ),
                ],
              ),
              ToySection.connection => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ConnectionSettingsView(
                    wifi: _wifi,
                    ble: _ble,
                    transport: profile.preferredTransport,
                    bluetoothDevice: profile.bluetoothDevice,
                    onConnectBluetooth:
                        saving
                            ? null
                            : (device) => _connectBluetooth(profile, device),
                    onChanged: saving ? null : _changeTransport,
                  ),
                  if (mic != null && mic.armed) ToyVolumeControl(mic.speaker),
                  Card(
                    child: ListTile(
                      leading: const Icon(Icons.settings_input_antenna_rounded),
                      title: const Text('Wi-Fi игрушки'),
                      subtitle: Text(
                        useBle && mic?.armed == true && mic?.networks == null
                            ? 'Нужна прошивка с NET=1'
                            : 'Настроить сети 2,4 ГГц через Bluetooth',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap:
                          saving ||
                                  (useBle &&
                                      mic?.armed == true &&
                                      mic?.networks == null)
                              ? null
                              : () => _setupWifi(profile),
                    ),
                  ),
                  if (useBle && _hasBluetoothBoard(profile)) ...[
                    if (_pairingState case final state?)
                      Text(_pairingStatus ?? state.label),
                    if (!signedIn)
                      TextButton(
                        onPressed: _pairToy,
                        child: const Text(
                          'Привязать к серверу через Bluetooth',
                        ),
                      ),
                    if (mic != null && !mic.armed) ...[
                      if (mic.status case final status?) Text(status),
                      OutlinedButton(
                        onPressed: mic.busy ? null : _ble.enableMicrophone,
                        child: const Text('Подключить микрофон ESP32'),
                      ),
                    ],
                  ],
                ],
              ),
            },
          ],
        ),
      ),
    );
  }
}
