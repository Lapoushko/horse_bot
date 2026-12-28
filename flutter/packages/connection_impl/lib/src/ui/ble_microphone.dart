import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'audio_repository.dart';
import 'toy_event.dart';
import 'toy_volume.dart';
import 'site_session.dart';
import 'wifi_setup.dart';
import 'voice_stream.dart';
import 'udp_audio.dart';
import 'mic_transport.dart';
import 'plan_repository.dart';

enum DialogStage {
  idle,
  recording,
  receivingMicrophone,
  processing,
  generatingVoice,
  sendingAudio,
  playing,
  completed,
  cancelled,
  error,
}

class ToyConnectionController extends ChangeNotifier {
  ToyConnectionController(
    this.deviceId,
    this.send, {
    this.wifi = false,
    this.name,
    this.onMtu,
    this.binary,
    this.peer,
  });
  final Future<bool> Function(Uint8List)? binary;
  final InternetAddress? peer;
  bool udp = false;
  bool mudp = false, raw = false, sending = false;
  DialogStage stage = DialogStage.idle;
  MicTransfer? _transfer;
  void receiveRaw(Uint8List frame) => _transfer?.receive(frame);
  void generating() {
    stage = DialogStage.generatingVoice;
    notifyListeners();
  }

  bool streaming = false;
  SiteSession? sites;
  bool get canRegisterSites =>
      !_closed &&
      armed &&
      turn == null &&
      !busy &&
      stage != DialogStage.recording;
  Future<void> registerSites(List<SiteBinding> entries) async {
    await sites?.register(entries, () => canRegisterSites);
  }

  var metrics = <String, String>{};
  final clock = Stopwatch();
  void mark(String label) {
    metrics[label] = '${clock.elapsedMilliseconds} мс';
  }

  void resetMetrics() {
    metrics = <String, String>{};
    clock
      ..reset()
      ..start();
    mark('TURN');
  }

  String get diagnostics =>
      metrics.entries.map((e) => '${e.key} · ${e.value}').join('\n');

  final bool wifi;
  final String? name;
  final void Function(int)? onMtu;
  String? transferTiming;
  bool v2 = false;
  String? turn;
  int? readyBytes, readyId;
  Future<bool> negotiate() async {
    String caps;
    try {
      caps = await _exchange(
        'CAPS',
        (s) => s.startsWith('CAPS ') || s.startsWith('ERR '),
        timeout: const Duration(seconds: 3),
      );
    } on TimeoutException {
      if (!wifi) {
        return false;
      }
      rethrow;
    }
    if (!caps.startsWith('CAPS 2 ')) {
      if (!wifi) {
        return false;
      }
      throw const FormatException();
    }
    final mtu = RegExp(r'MTU=(\d+)').firstMatch(caps);
    if (mtu != null) {
      onMtu?.call(int.parse(mtu[1]!));
    }
    await _expect('PROTO 2', 'PROTO 2 OK');
    v2 = true;
    final options = caps.split(' ');
    bool volumeSupported = false;
    if (options.contains('VOL=1')) {
      try {
        final current = await _exchange(
          'CAPS',
          (line) => line.startsWith('CAPS ') || line.startsWith('ERR '),
          timeout: const Duration(seconds: 2),
        );
        volumeSupported = current.split(' ').contains('VOL=1');
      } on TimeoutException {
        // A missing optional capability must not disable voice.
      }
    }

    mudp = wifi && peer != null && options.contains('MUDP=1');
    raw = wifi && options.contains('RAW=1');
    streaming = false;
    if (options.contains('STREAM=1') &&
        options.contains('WIN=8') &&
        (wifi
            ? binary != null && options.contains('BIN=480')
            : options.contains('BIN=0'))) {
      try {
        await _expect('STREAM 1', 'STREAM 1 OK');
        streaming = true;
      } on TimeoutException {
        streaming = false;
      } on FormatException {
        streaming = false;
      }
    }
    udp = streaming && wifi && peer != null && options.contains('UDP=1');
    if (kDebugMode) {
      debugPrint(
        'ToyAudio ready wifi=$wifi stream=$streaming udp=$udp mudp=$mudp raw=$raw',
      );
    }
    await _expect('AUDIO DIALOG', 'AUDIO DIALOG OK');
    dialog = armed = voiceAvailable = true;
    if (options.contains('SITE=1')) sites = SiteSession(send);
    if (volumeSupported) speaker.start();
    if (!wifi && _authorizedBle && options.contains('NET=1')) {
      networks = WifiSetup((command) async {
        if (_closed || !_authorizedBle || wifi) return false;
        return send(command);
      });
    }
    downloadOverWifi = false;
    _report('ESP32 v2 готова. Нажми кнопку для записи и ещё раз для отправки.');
    return true;
  }

  Future<void> _expect(String command, String ok) async {
    final line = await _exchange(
      command,
      (s) => s == ok || s.contains('ERR ') || s.startsWith('ERR'),
    );
    if (line != ok) {
      throw const FormatException(
        'Плата отклонила команду v2. Проверь другой канал связи.',
      );
    }
  }

  Future<void> release() async {
    if (!v2 || _closed) {
      return;
    }
    _invalidateReply();
    try {
      await _expect('RELEASE', 'RELEASE OK');
    } catch (_) {}
  }

  Future<int> request() async {
    if (_closed || busy || !armed) {
      throw const FormatException('Плата занята или отключена.');
    }
    busy = true;
    try {
      final line = await _exchange(
        'REQUEST',
        (s) => s.startsWith('TURN Q') || s.startsWith('ERR '),
      );
      if (turn == null || line != 'TURN $turn') {
        throw const FormatException('ESP32 не приняла запрос.');
      }
      return replyGeneration;
    } on TimeoutException {
      throw const FormatException('ESP32 не ответила на запрос.');
    } finally {
      busy = false;
      if (!_closed) {
        notifyListeners();
      }
    }
  }

  Future<void> previewRecording(Uint8List wav) async {
    if (!v2) {
      await playVoice(wav);
      return;
    }
    try {
      final g = await request();
      await perform(g, [], [wav]);
    } catch (_) {
      _reportVoice('Не удалось воспроизвести запись на плате.');
    }
  }

  Future<void> localPlan(List<List<String>> steps) async {
    try {
      final g = await request();
      await perform(g, steps, []);
    } catch (_) {
      _reportVoice('Команда не завершена. Проверь связь с ESP32.');
    }
  }

  Future<void> perform(
    int generation,
    List<List<String>> steps,
    List<Uint8List> clips, {
    int? siteSlot,
    SiteDispatch? dispatch,
  }) async {
    final ref = turn;
    if (ref == null || _closed || generation != replyGeneration || busy) {
      return;
    }
    busy = true;
    transferTiming = null;
    final transferClock = Stopwatch()..start();
    bool current() => !_closed && turn == ref && generation == replyGeneration;
    void check() {
      if (!current()) {
        throw const FormatException('Запрос отменён.');
      }
    }

    final id = Random.secure().nextInt(0x7ffffffe) + 1;
    final end = Completer<bool>();
    final stats = metrics;
    final useStream = streaming && steps.isEmpty;
    final useUdp = useStream && udp;
    final transport =
        useUdp
            ? 'UDP'
            : wifi
            ? 'TCP'
            : 'BLE';
    final bytes =
        clips.fold<int>(0, (n, c) => n + c.length) - (useStream ? 44 : 0);
    stats['Канал'] = wifi ? 'AUDIO $transport' : 'BLE';
    sending = clips.isNotEmpty;
    stage = DialogStage.sendingAudio;
    stats['Аудио'] = '$bytes байт';
    stats['Повторы'] = '0';
    stats['BUFFERING'] = '0';
    mark('Отправка на ESP32');
    var stalls = 0;
    String? reason;
    void elapsed(String label) {
      stats.putIfAbsent(label, () => '${transferClock.elapsedMilliseconds} мс');
    }

    final sub = _lines.stream.listen(
      (s) {
        if (end.isCompleted) {
          return;
        }
        if (s == 'AUDIO PLAYING') elapsed('PLAYING от отправки');
        if (s == 'STREAM BUFFERING') stats['BUFFERING'] = '${++stalls}';
        if (s == 'AUDIO DONE') elapsed('DONE от отправки');
        if (s.startsWith('TURN ') || s.startsWith('MIC recording')) {
          reason = 'Запрос заменён';
          end.complete(false);
          return;
        }
        if (siteSlot != null &&
            s.startsWith('SITE ERR ') &&
            s != 'SITE ERR stale') {
          sites?.cancel();
          reason = 'Игрушка отклонила команду сайта.';
          end.complete(false);
          return;
        }
        if (s == (steps.isEmpty ? 'AUDIO DONE' : 'PLAN $id PLAN DONE')) {
          if (siteSlot != null) sites?.cancel();
          end.complete(true);
        } else if (s.startsWith('STREAM ERR ') ||
            s.startsWith('PLAN $id ERR ') ||
            s.startsWith('ERR ') ||
            s.startsWith('AUDIO ERR ') ||
            s == 'AUDIO STOPPED' ||
            s == 'AUDIO TIMEOUT') {
          reason =
              siteSlot == null
                  ? s
                  : s.endsWith('site_unavailable')
                  ? 'Исполнитель недоступен.'
                  : s.endsWith('site_denied')
                  ? 'Действие запрещено.'
                  : 'Нет подтверждения открытия. Проверьте браузер.';
          sites?.cancel();
          end.complete(false);
        }
      },
      onDone: () {
        if (!end.isCompleted) {
          end.complete(false);
        }
      },
    );
    try {
      if (steps.isEmpty && clips.isEmpty) {
        await stopVoice(generation: generation);
        return;
      }
      if (steps.length > 16 ||
          clips.length > 4 ||
          (steps.isEmpty
              ? clips.length != 1
              : steps.expand((s) => s).where((a) => a == 'say').length !=
                  clips.length)) {
        throw const FormatException('Проверь шаги и число реплик.');
      }
      if (streaming && steps.isEmpty) {
        final wav = clips.single;
        final pcm = pcmFromWav(
          wav,
          wav.length - 44,
          maxBytes: maxVoiceBytes - 44,
        );
        if (useUdp) {
          await UdpAudio().upload(
            ref,
            pcm,
            peer!,
            _lines.stream,
            send,
            check,
            (n) => stats['Повторы'] = '$n',
          );
        } else {
          transferTiming = await VoiceStream().upload(
            ref,
            pcm,
            _lines.stream,
            send,
            wifi ? binary : null,
            check,
            _reportVoice,
          );
        }
      } else {
        for (int i = 0; i < clips.length; i++) {
          await const AudioRepository().upload(
            transfer: AudioTransfer(ref, steps.isEmpty ? 0 : i + 1, clips[i]),
            exchange: _exchange,
            check: check,
            report: _reportVoice,
          );
        }
      }
      check();
      if (bytes > 0) {
        sending = false;
        elapsed('Последний ACK от отправки');
        stats['Скорость'] =
            '${(bytes / max(1, transferClock.elapsedMilliseconds)).toStringAsFixed(1)} кБ/с';
        if (useUdp) transferTiming = diagnostics;
      }
      if (steps.isNotEmpty) {
        final payload = const PlanRepository().encode(
          ToyPlan(
            id,
            ref,
            steps,
            clips.length,
            sites: [if (siteSlot != null) siteSlot],
          ),
        );
        if (siteSlot != null) {
          if (sites == null || dispatch == null) {
            throw const FormatException(
              'Требуется прошивка с поддержкой сайтов.',
            );
          }
          sites!.arm(siteSlot, dispatch);
        }
        if (utf8.encode(payload).length > 511 || !await send(payload)) {
          throw const FormatException('Не удалось передать план ESP32.');
        }
      }
      if (clips.isNotEmpty && transferTiming == null) {
        final seconds = (transferClock.elapsedMilliseconds / 1000)
            .toStringAsFixed(1);
        transferTiming = 'Передача WAV · $seconds с';
      }
      _reportVoice('Жду завершения на ESP32…');
      if (!await end.future.timeout(
        Duration(
          seconds:
              (siteSlot == null ? 8 : 35) +
              steps.length * 3 +
              clips.length * 31,
        ),
      )) {
        throw FormatException(reason ?? 'Связь с ESP32 прервана.');
      }
      if (current()) {
        _invalidateReply();
        stage = DialogStage.completed;
        mark('Диалог от TURN');
        _reportVoice('ESP32 завершила выполнение.');
      }
    } catch (error) {
      final message =
          reason ??
          (error is FormatException && error.message.isNotEmpty
              ? error.message
              : error is TimeoutException
              ? 'Нет подтверждения завершения ESP32.'
              : 'Ошибка $transport на этапе передачи (${error.runtimeType}).');
      stats['Ошибка'] = message;
      if (current()) {
        stage = DialogStage.error;
      }
      if (current()) {
        if (useUdp && !stats.containsKey('PLAYING от отправки')) udp = false;
        await stopVoice(generation: generation);
      }
      throw FormatException(message);
    } finally {
      sites?.cancel();
      sending = false;
      if (kDebugMode &&
          !stats.containsKey('Ошибка') &&
          identical(stats, metrics) &&
          generation + 1 == replyGeneration) {
        debugPrint('ToyAudio ${diagnostics.replaceAll('\n', ' | ')}');
      }
      await sub.cancel();
      busy = false;
      if (!_closed) {
        notifyListeners();
      }
    }
  }

  static const _keys = MethodChannel('esp32toy/owner_keys');
  static const maxPcmBytes = 160000;
  final String deviceId;
  final Future<bool> Function(String) send;
  final _lines = StreamController<String>.broadcast(sync: true);
  final _recordings = StreamController<MicRecording>.broadcast();
  bool _closed = false;
  bool busy = false;
  bool armed = false;
  bool downloadOverWifi = true;
  int? _lastId;
  int? _waitingId;
  int get replyGeneration => _replyGeneration;
  int _replyGeneration = 0;
  bool _checkingMic = false;
  bool _uploadingVoice = false;
  bool voiceAvailable = false;
  bool dialog = false;
  Future<void>? initialAuth;
  bool _authorizedBle = false;
  bool firstPair = false;
  WifiSetup? networks;
  late final speaker = ToyVolume(send);
  String? voiceStatus;
  static const maxVoiceBytes = AudioRepository.maxVoiceBytes;
  static final _audioState = RegExp(
    r'^AUDIO (idle|recording|waiting|upload|playing) volume=(\d{1,3}) mode=(dialog|local)$',
  );
  String? status;

  Stream<MicRecording> get micRecordings => _recordings.stream;
  Stream<Uint8List> get recordings =>
      micRecordings.map((recording) => recording.pcm);

  void _report(String message) {
    if (_closed) return;
    status = message;
    notifyListeners();
  }

  Future<String> exchangeCloud(
    String command,
    bool Function(String) matches, {
    required Duration timeout,
  }) => _exchange(command, matches, timeout: timeout);

  Future<String> _exchange(
    String command,
    bool Function(String) matches, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final response = Completer<String>();
    final subscription = _lines.stream.listen(
      (line) {
        if (!response.isCompleted && matches(line)) response.complete(line);
      },
      onDone: () {
        if (!response.isCompleted) response.complete('');
      },
    );
    try {
      if (_closed || !await send(command)) {
        throw const FormatException('Связь с игрушкой прервалась.');
      }
      final line = await response.future.timeout(timeout);
      if (line.isEmpty) {
        throw const FormatException('Связь с игрушкой прервалась.');
      }
      return line;
    } finally {
      await subscription.cancel();
    }
  }

  Future<void> enable({bool allowPairing = true}) async {
    if (busy || armed || _closed) return;
    busy = true;
    try {
      var key = await _keys.invokeMethod<String>('read', {'id': deviceId});
      if (key == null && name?.startsWith('Toy-') == true) {
        key = await _keys.invokeMethod<String>('read', {'id': name});
      }
      if (!allowPairing && key == null) return;
      _report('Подключаю микрофон ESP32…');
      final pairing = await _exchange(
        'PAIR STATUS',
        (line) => line.startsWith('PAIR '),
      );
      final enrolling = pairing == 'PAIR UNLINKED' && allowPairing;
      if (!enrolling && (pairing != 'PAIR LINKED' || key == null)) {
        throw const FormatException(
          'Для микрофона нужна привязка платы и ключ владельца.',
        );
      }
      final verb = enrolling ? 'PAIR' : 'AUTH';
      final ready = await _exchange(verb, (line) {
        if (line == 'PAIR WAIT BUTTON') {
          _report('Коротко нажми кнопку ESP32, чтобы подтвердить привязку.');
          return false;
        }
        return line.startsWith('PAIR ') || line.startsWith('AUTH ');
      }, timeout: const Duration(seconds: 32));
      if (ready != '$verb READY') {
        throw const FormatException(
          'Плата не подтвердила защищённое подключение.',
        );
      }
      if (key == null) {
        final random = Random.secure();
        key =
            List.generate(
              32,
              (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
            ).join();
        await _keys.invokeMethod<void>('write', {'id': deviceId, 'key': key});
      }
      final result = await _exchange(
        '$verb KEY $key',
        (line) => line.startsWith('PAIR ') || line.startsWith('AUTH '),
      );
      if (result != '$verb OK') {
        throw const FormatException('Плата отклонила ключ владельца.');
      }
      if (name?.startsWith('Toy-') == true) {
        await _keys.invokeMethod<void>('write', {'id': name, 'key': key});
      }
      _authorizedBle = !wifi;
      firstPair = enrolling;
      if (await negotiate()) {
        return;
      }
      final mic = await _exchange(
        'MIC ARM',
        (line) =>
            line.startsWith('MIC ') && line.contains('armed=') ||
            line.startsWith('MIC ERR '),
      );
      if (!mic.contains(' armed=1 ')) {
        throw const FormatException('Плата не включила режим записи.');
      }
      armed = true;
      try {
        await _audioCommand('AUDIO DIALOG');
      } catch (_) {
        // Earlier firmware only supports microphone recording.
      }
      _report('Микрофон ESP32 готов. Нажми кнопку платы, чтобы начать запись.');
    } on FormatException catch (error) {
      _report(error.message);
    } on TimeoutException {
      _report('Плата не ответила. Повтори подключение микрофона.');
    } catch (_) {
      _report('Не удалось подключить микрофон ESP32.');
    } finally {
      busy = false;
      if (!_closed) notifyListeners();
    }
  }

  void receive(String line) {
    if (_closed) return;
    if (line.startsWith('SITE ')) {
      sites?.receive(line);
      if (!line.startsWith('SITE ERR ')) return;
    }
    if (line.startsWith('NET ')) {
      networks?.receive(line);
      return;
    }
    if (speaker.receive(line)) return;
    _transfer?.receive(line);
    if (line.startsWith('MIC UDP ')) return;
    final state = ToyEvent.parse(line);
    final statusReply = _checkingMic && state != null;
    if (statusReply) _checkingMic = false;
    if (v2) {
      if (RegExp(r'^TURN [MQ]\d+$').hasMatch(line)) {
        _invalidateReply();
        turn = line.substring(5);
        resetMetrics();
        transferTiming = null;
        if (turn!.startsWith('M')) {
          final id = int.parse(turn!.substring(1));
          _waitingId = id;
          if (id == readyId &&
              readyBytes != null &&
              readyBytes! <= maxPcmBytes &&
              readyBytes! > 0) {
            unawaited(
              _startRecordingTransfer(id, readyBytes!, replyGeneration),
            );
            readyId = null;
            readyBytes = null;
          } else {
            _report('Проверь запись. Для сервера нужна фраза до 5 секунд.');
            unawaited(stopVoice(generation: replyGeneration));
          }
        }
      }
      if (line == 'MIC ERR no_signal') {
        _report('Нет сигнала микрофона ESP32.');
      }
      if (state?.complete == true) {
        readyId = state!.recordId;
        readyBytes = state.byteCount;
        return;
      }
    }
    _lines.add(line);
    switch (line) {
      case 'AUDIO PLAYING':
        stage = DialogStage.playing;
        _waitingId = null;
        _reportVoice('ESP32 воспроизводит ответ.');
      case 'AUDIO DONE':
        _reportVoice('ESP32 завершила воспроизведение.');
      case 'AUDIO STOPPED':
      case 'AUDIO TIMEOUT':
        if (stage != DialogStage.error) {
          stage =
              line == 'AUDIO TIMEOUT'
                  ? DialogStage.error
                  : DialogStage.cancelled;
        }
        _invalidateReply();
        _reportVoice('Воспроизведение или ожидание отменено.');
      default:
        if (!v2 &&
            line.startsWith('Presses: ') &&
            (_waitingId != null || _uploadingVoice)) {
          _invalidateReply();
        }
    }
    if (!armed || statusReply || state == null) return;
    if (state.state == MicState.recording) {
      stage = DialogStage.recording;
      readyId = null;
      readyBytes = null;
      _invalidateReply();
    }
    if (busy) return;
    switch (state.state) {
      case MicState.idle:
        break;
      case MicState.recording:
        _report('ESP32 записывает. Нажми кнопку ещё раз, чтобы закончить.');
      case MicState.error:
        _report('ESP32 сообщила об ошибке записи.');
      case MicState.ready:
      case MicState.full:
        final id = state.recordId;
        final bytes = state.byteCount;
        if (id == _lastId) return;
        if (dialog) {
          _invalidateReply();
          _waitingId = id;
        }
        if (state.sampleRate != 16000 || bytes < 2 || bytes > maxPcmBytes) {
          if (dialog) unawaited(stopVoice(generation: replyGeneration));
          _report(
            'Для сервера нужна запись с ESP32 длительностью до 5 секунд.',
          );
          return;
        }
        unawaited(_download(id, bytes));
    }
  }

  Future<void> _startRecordingTransfer(int id, int size, int generation) async {
    while (busy && !_closed && generation == replyGeneration) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    if (!_closed && generation == replyGeneration) await _download(id, size);
  }

  Future<void> _download(int id, int pcmBytes) async {
    if (v2 || !downloadOverWifi) {
      await _downloadBluetooth(id, pcmBytes);
      return;
    }
    busy = true;
    final generation = replyGeneration;
    _report('Получаю WAV с ESP32…');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    client.findProxy = (_) => 'DIRECT';
    try {
      final line = await _exchange(
        'MIC FILE $id',
        (line) =>
            line.startsWith('MIC FILE $id ') || line.startsWith('MIC ERR '),
      );
      final fields = line.split(' ');
      final size = pcmBytes + 44;
      if (fields.length != 5 || int.tryParse(fields[3]) != size) {
        throw const FormatException(
          'ESP32 не выдала файл. Проверь Wi-Fi платы.',
        );
      }
      final uri = wavAddress(fields[4]);
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength != size) {
        throw const FormatException('ESP32 вернула неполный WAV.');
      }
      final wav = await response
          .fold(BytesBuilder(), (buffer, bytes) {
            if (buffer.length + bytes.length > size) {
              throw const FormatException(
                'Файл ESP32 превышает ожидаемый размер.',
              );
            }
            return buffer..add(bytes);
          })
          .timeout(const Duration(seconds: 12));
      if (_closed) return;
      final pcm = pcmFromWav(wav.takeBytes(), pcmBytes);
      _lastId = id;
      mark('Запись получена');
      _recordings.add(MicRecording(id, generation, pcm));
      _report('Запись ESP32 получена.');
    } on FormatException catch (error) {
      await stopVoice(generation: generation);
      _report(error.message);
    } catch (_) {
      await stopVoice(generation: generation);
      _report(
        'Не удалось загрузить WAV. Подключи телефон и ESP32 к одной сети Wi-Fi.',
      );
    } finally {
      client.close(force: true);
      busy = false;
      if (!_closed) notifyListeners();
    }
  }

  Future<void> _downloadBluetooth(int id, int pcmBytes) async {
    busy = true;
    final generation = replyGeneration;
    _report('Получаю запись с ESP32 по выбранному каналу…');
    final pcm = Uint8List(pcmBytes);
    final transfer = _transfer = MicTransfer(id, pcm, send);
    final watch = Stopwatch()..start();
    stage = DialogStage.receivingMicrophone;
    final stats = metrics;
    stats['Запись'] = '${pcmBytes / 32} мс';
    try {
      var received = 0;
      for (final mode in [
        if (mudp) 'MIC UDP',
        if (raw) 'MIC RAW TCP',
        wifi ? 'MIC READ' : 'BLE MIC READ',
      ]) {
        transfer.check();
        stats['Вход'] = mode;
        if (mode.endsWith('READ')) break;
        try {
          if (mode == 'MIC UDP') {
            await transfer.udp(peer!);
          } else {
            await transfer.raw();
          }
          transfer.check();
          received = pcmBytes;
          break;
        } catch (error) {
          transfer.check();
          stats['Резерв после $mode'] =
              error is FormatException
                  ? error.message
                  : error.runtimeType.toString();
          pcm.fillRange(0, pcm.length, 0);
        }
      }
      stats['Недоставлено в срок'] = '${transfer.lost}';
      stats['Повторы MIC'] = '${transfer.retries}';
      final legacy = received == 0;

      var lastPercent = 0;
      while (received < pcmBytes) {
        if (_closed || generation != replyGeneration) {
          return;
        }
        final offset = received ~/ 2;
        final prefix = 'MIC DATA $id $offset ';
        final line = await _exchange(
          'MIC READ $id $offset',
          (line) =>
              line.startsWith(prefix) ||
              line.startsWith('MIC ERR ') ||
              line == 'MIC EOF',
        );
        if (!line.startsWith(prefix)) {
          throw const FormatException('ESP32 прервала передачу записи.');
        }
        final chunk = base64Decode(line.substring(prefix.length));
        if (chunk.isEmpty ||
            chunk.length.isOdd ||
            chunk.length > (wifi ? 384 : 72) ||
            received + chunk.length > pcm.length) {
          throw const FormatException('ESP32 прислала неверный блок записи.');
        }
        pcm.setAll(received, chunk);
        received += chunk.length;
        final percent = received * 100 ~/ pcmBytes;
        if (percent >= lastPercent + 5) {
          lastPercent = percent;
          _report('Получаю запись по выбранному каналу: $percent%.');
        }
      }
      if (legacy && v2 && generation == replyGeneration) {
        final offset = received ~/ 2;
        await _expect('MIC READ $id $offset', 'MIC EOF');
      }
      if (_closed || generation != replyGeneration) return;
      _lastId = id;
      mark('Запись получена');
      metrics['Вход PCM'] = '$pcmBytes байт';
      stats['Приём'] = '${watch.elapsedMilliseconds} мс';
      stats['Скорость MIC'] =
          '${(pcmBytes / max(1, watch.elapsedMilliseconds)).toStringAsFixed(1)} кБ/с';
      stage = DialogStage.processing;
      _recordings.add(MicRecording(id, generation, pcm));
      _report('Запись ESP32 получена по выбранному каналу.');
    } catch (error) {
      pcm.fillRange(0, pcm.length, 0);
      if (generation != replyGeneration || _closed) return;
      stage = DialogStage.error;
      final detail =
          error is FormatException
              ? error.message
              : error.runtimeType.toString();
      final message = '${stats["Вход"]}: $detail';
      stats['Ошибка'] = message;
      await stopVoice(generation: generation);
      _report(message);
    } finally {
      transfer.cancel();
      _transfer = null;
      busy = false;
      if (!_closed) notifyListeners();
    }
  }

  void _reportVoice(String message) {
    if (_closed) return;
    voiceStatus = message;
    notifyListeners();
  }

  void _invalidateReply() {
    sites?.cancel();
    _transfer?.cancel();
    turn = null;
    _waitingId = null;
    _replyGeneration++;
  }

  Future<String> _audioCommand(String command) async {
    final line = await _exchange(
      command,
      (value) => _audioState.hasMatch(value) || value.startsWith('AUDIO ERR '),
    );
    final state = _audioState.firstMatch(line);
    if (state == null) {
      throw const FormatException('ESP32 отклонила аудиокоманду.');
    }
    voiceAvailable = true;

    dialog = state[3] == 'dialog';
    if (!_closed) notifyListeners();
    return state[1]!;
  }

  Future<void> setDialogMode(bool enabled) async {
    try {
      _invalidateReply();
      final command = enabled ? 'AUDIO DIALOG' : 'AUDIO LOCAL';
      if (v2) {
        await _expect(command, '$command OK');
        dialog = enabled;
      } else {
        await _audioCommand(command);
      }
      _reportVoice(
        enabled ? 'Голосовой диалог включён.' : 'Локальный повтор включён.',
      );
    } catch (_) {
      _reportVoice('Не удалось изменить режим ESP32.');
    }
  }

  Future<void> stopVoice({int? generation}) async {
    if (v2) {
      if (_closed ||
          (generation != null &&
              (turn == null || generation != replyGeneration))) {
        return;
      }
      _invalidateReply();
      try {
        await _expect('AUDIO STOP', 'AUDIO STOPPED');
      } catch (_) {}
      return;
    }
    if (!voiceAvailable ||
        _closed ||
        (generation != null &&
            (_replyGeneration != generation || _waitingId == null))) {
      return;
    }
    _invalidateReply();
    try {
      await _audioCommand('AUDIO STOP');
      _reportVoice('Ожидание или воспроизведение остановлено.');
    } catch (_) {
      _reportVoice('ESP32 не подтвердила остановку.');
    }
  }

  Future<bool> playAndWait(Uint8List wav, {int? generation}) async {
    final done = Completer<bool>();
    void finish(bool ok) {
      if (!done.isCompleted) {
        done.complete(ok);
      }
    }

    final sub = _lines.stream.listen((line) {
      if (line == 'AUDIO DONE') {
        finish(true);
      }
      if (line == 'AUDIO STOPPED' ||
          line == 'AUDIO TIMEOUT' ||
          line.startsWith('AUDIO ERR ')) {
        finish(false);
      }
    }, onDone: () => finish(false));
    try {
      if (!await playVoice(wav, generation: generation)) {
        return false;
      }
      return await done.future.timeout(
        const Duration(seconds: 35),
        onTimeout: () => false,
      );
    } finally {
      await sub.cancel();
    }
  }

  Future<bool> playVoice(Uint8List wav, {int? generation}) async {
    if (_closed || busy || !voiceAvailable) return false;
    final expected = _waitingId;
    if (generation == null) _invalidateReply();
    final attempt = generation ?? _replyGeneration;
    bool current() => !_closed && attempt == _replyGeneration;
    if (!current() || (generation != null && (expected == null || !dialog))) {
      return false;
    }
    busy = true;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    client.findProxy = (_) => 'DIRECT';
    final beforePut = voiceStatus;
    try {
      pcmFromWav(wav, wav.length - 44, maxBytes: maxVoiceBytes - 44);
      if (generation != null) {
        _checkingMic = true;
        final recording = await _exchange(
          'MIC STATUS',
          (line) => ToyEvent.parse(line) != null,
        );
        final state = ToyEvent.parse(recording)!;
        if (!current() ||
            state.recordId != expected ||
            !state.complete ||
            await _audioCommand('AUDIO STATUS') != 'waiting' ||
            !dialog) {
          return false;
        }
      }
      if (!current()) return false;
      _uploadingVoice = true;
      final ticket = await _exchange(
        'AUDIO PUT',
        (line) =>
            line.startsWith('AUDIO URL ') || line.startsWith('AUDIO ERR '),
      );
      if (!current()) return false;
      if (!ticket.startsWith('AUDIO URL ')) {
        throw const FormatException(
          'ESP32 не разрешила загрузку ответа. Проверь Wi-Fi.',
        );
      }
      final uri = wavAddress(ticket.substring(10), voice: true);
      final request = await client.putUrl(uri);
      if (!current()) {
        request.abort();
        return false;
      }
      request.followRedirects = false;
      request.contentLength = wav.length;
      request.headers.contentType = ContentType('audio', 'wav');
      request.add(wav);
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      if (!current()) return false;
      if (response.statusCode == HttpStatus.accepted) {
        _waitingId = null;
      } else {
        await stopVoice(generation: generation);
      }
      switch (response.statusCode) {
        case HttpStatus.accepted:
          if (voiceStatus == beforePut) {
            _reportVoice('ESP32 приняла голосовой ответ.');
          }
        case HttpStatus.badRequest:
          _reportVoice('ESP32 отклонила формат WAV.');
        case HttpStatus.serviceUnavailable:
          _reportVoice(
            'ESP32 не смогла запустить динамик или выделить память.',
          );
        default:
          _reportVoice('ESP32 отклонила голосовой ответ.');
      }
      return response.statusCode == HttpStatus.accepted;
    } on FormatException catch (error) {
      if (current()) {
        await stopVoice(generation: generation);
        _reportVoice(error.message);
      }
      return false;
    } catch (_) {
      if (current()) {
        _reportVoice('Нет подтверждения от ESP32. Повтор не отправлен.');
      }
      return false;
    } finally {
      _checkingMic = false;
      _uploadingVoice = false;
      client.close(force: true);
      busy = false;
      if (!_closed) notifyListeners();
    }
  }

  static Uri wavAddress(String url, {bool voice = false}) {
    final uri = Uri.tryParse(url);
    final address = uri == null ? null : InternetAddress.tryParse(uri.host);
    if (uri == null ||
        uri.scheme != 'http' ||
        address?.type != InternetAddressType.IPv4 ||
        address?.address != uri.host ||
        uri.port != (voice ? 8081 : 8080) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !RegExp(
          voice ? r'^/voice/[0-9a-f]{32}$' : r'^/mic/[0-9a-f]{32}$',
        ).hasMatch(uri.path)) {
      throw const FormatException('Некорректный адрес WAV от ESP32.');
    }
    final ip = address!.rawAddress;
    if (!(ip[0] == 10 ||
        ip[0] == 172 && ip[1] >= 16 && ip[1] <= 31 ||
        ip[0] == 192 && ip[1] == 168)) {
      throw const FormatException('Адрес WAV должен быть в локальной сети.');
    }
    return uri;
  }

  static Uint8List pcmFromWav(
    Uint8List wav,
    int pcmBytes, {
    int maxBytes = maxPcmBytes,
  }) {
    bool tag(int offset, String value) =>
        String.fromCharCodes(wav.sublist(offset, offset + 4)) == value;
    final header = ByteData.sublistView(wav);
    if (pcmBytes < 2 ||
        pcmBytes.isOdd ||
        pcmBytes > maxBytes ||
        wav.length != pcmBytes + 44 ||
        !tag(0, 'RIFF') ||
        header.getUint32(4, Endian.little) != wav.length - 8 ||
        !tag(8, 'WAVE') ||
        !tag(12, 'fmt ') ||
        header.getUint32(16, Endian.little) != 16 ||
        header.getUint16(20, Endian.little) != 1 ||
        header.getUint16(22, Endian.little) != 1 ||
        header.getUint32(24, Endian.little) != 16000 ||
        header.getUint32(28, Endian.little) != 32000 ||
        header.getUint16(32, Endian.little) != 2 ||
        header.getUint16(34, Endian.little) != 16 ||
        !tag(36, 'data') ||
        header.getUint32(40, Endian.little) != pcmBytes) {
      throw const FormatException(
        'ESP32 вернула WAV в неподдерживаемом формате.',
      );
    }
    return Uint8List.sublistView(wav, 44);
  }

  @override
  void dispose() {
    _closed = true;
    sites?.close();
    networks?.close();
    speaker.dispose();
    _transfer?.cancel();
    unawaited(_lines.close());
    unawaited(_recordings.close());
    super.dispose();
  }
}

typedef BleMicrophone = ToyConnectionController;
