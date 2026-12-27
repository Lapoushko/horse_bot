import 'dart:async';
import 'dart:convert';
import 'dart:collection';

import 'package:connection_api/connection_api.dart';
import 'package:flutter/foundation.dart';

import 'dart:io';
import 'package:flutter/services.dart';
import 'ble_microphone.dart';
import 'owner_tcp.dart';

class WifiReceiveViewModel extends ChangeNotifier {
  WifiReceiveViewModel(this._receiver);

  final ToyWifiReceiver _receiver;
  final _packets = <ToyWifiPacket>[];
  ToyWifiSession? _session;
  StreamSubscription<ToyWifiPacket>? _subscription;
  bool _isStarting = false;
  bool _disposed = false;
  String? _errorMessage;
  String? _boardAddress;
  bool get isStarting => _isStarting;
  bool get isReceiving => _session != null;
  bool get hasBoard => microphone?.armed == true;
  Future<bool> get planCompletion => Future.value(false);
  bool get isRunningPlan => microphone?.busy == true;
  bool get canBlink => hasBoard && !isRunningPlan;
  String? get planStatus => microphone?.voiceStatus;
  String? get errorMessage => _errorMessage;
  List<String> get addresses => _session?.addresses ?? const [];
  int get port => _session?.port ?? toyWifiUdpPort;
  List<ToyWifiPacket> get packets => UnmodifiableListView(_packets);

  Future<void> start() async {
    if (_isStarting || isReceiving || _disposed) return;
    _isStarting = true;
    _errorMessage = null;
    notifyListeners();

    try {
      final session = await _receiver.open();
      if (_disposed) {
        session.close();
        return;
      }
      _session = session;
      _packets.clear();
      _subscription = session.packets.listen(
        _recordPacket,
        onError: (Object error, StackTrace stack) => _connectionEnded(),
        onDone: _connectionEnded,
      );
      _discover();
      _timer = Timer.periodic(const Duration(seconds: 4), (_) {
        if (!connecting && !hasBoard) {
          _discover();
        }
      });
    } catch (error) {
      debugPrint('Could not open UDP receiver: $error');
      _close();
      _errorMessage =
          'Не удалось запустить приём. Проверьте подключение к Wi-Fi.';
    } finally {
      _isStarting = false;
      if (!_disposed) notifyListeners();
    }
  }

  String? rememberedName, rememberedId;
  String? colors, foundName;
  WifiToyTransport? _tcp;
  Timer? _timer;
  BleMicrophone? microphone;
  bool connecting = false;
  int _epoch = 0;
  static const keys = MethodChannel('esp32toy/owner_keys');
  Future<String?> _key(String id) =>
      keys.invokeMethod<String>('read', {'id': id});
  Future<void> _save(String id, String key) =>
      keys.invokeMethod<void>('write', {'id': id, 'key': key});
  void _discover() {
    _session?.send('DISCOVER 2', '255.255.255.255', toyWifiUdpPort);
  }

  void blink() {
    microphone?.localPlan([
      ['blink'],
    ]);
  }

  void runPlan(String name, List<List<String>> steps) {
    microphone?.localPlan(steps);
  }

  void _recordPacket(ToyWifiPacket packet) {
    if (hasBoard || connecting) {
      return;
    }
    if (packet.message == 'ESP32 online') {
      _session?.send('DISCOVER 2', packet.sender, toyWifiUdpPort);
      return;
    }
    final m = RegExp(
      r'^TOY 2 (Toy-[0-9a-fA-F]{6}) TCP 4211$',
    ).firstMatch(packet.message);
    if (m == null) {
      return;
    }
    final name = m[1]!;
    if (rememberedName?.startsWith('Toy-') == true && rememberedName != name) {
      return;
    }
    if (foundName != null && foundName != name) {
      return;
    }
    _boardAddress = packet.sender;
    if (foundName == null) {
      foundName = name;
      _packets
        ..clear()
        ..add(packet);
      unawaited(connect());
    }
  }

  Future<void> connect({bool pair = false}) async {
    final name = foundName, ip = _boardAddress;
    if (name == null || ip == null || connecting || hasBoard) {
      return;
    }
    final epoch = ++_epoch;
    bool valid() => epoch == _epoch && !_disposed;
    connecting = true;
    _errorMessage = null;
    notifyListeners();
    try {
      var key = await _key(name);
      if (key == null && rememberedName == name && rememberedId != null) {
        key = await _key(rememberedId!);
      }
      final pending = await _key('pending/$name');
      if (!pair) {
        key ??= pending;
      }
      if (!valid()) {
        return;
      }
      if (key == null && !pair) {
        _errorMessage =
            'Ключ не найден. Для уже привязанной платы подключись один раз через Bluetooth на этом телефоне.';
        return;
      }
      final tcp = WifiToyTransport(
        await Socket.connect(ip, 4211, timeout: const Duration(seconds: 5)),
      );
      if (!valid()) {
        tcp.close();
        return;
      }
      _tcp = tcp;
      String? enrolled;
      await tcp
          .login(
            key,
            (k) async {
              if (!valid()) {
                throw const FormatException();
              }
              enrolled = k;
              await _save('pending/$name', k);
            },
            (c) {
              if (valid()) {
                colors = c;
                notifyListeners();
              }
            },
          )
          .timeout(Duration(seconds: key == null ? 55 : 8));
      if (!valid()) {
        return;
      }
      await _save(name, key ?? enrolled!);
      if (pending != null || enrolled != null) {
        await keys.invokeMethod<void>('delete', {'id': 'pending/$name'});
      }
      if (!valid()) {
        return;
      }
      colors = null;
      final mic =
          microphone = BleMicrophone(
            name,
            tcp.send,
            wifi: true,
            binary: tcp.sendBinary,
            peer: tcp.socket.remoteAddress,
          )..addListener(notifyListeners);
      bool awaitingPong = false;
      Future<void> listen() async {
        try {
          while (valid()) {
            final frame = await tcp.readFrame();
            if (valid()) {
              if (frame.first == 0xb1) {
                mic.receiveRaw(frame);
                continue;
              }
              final line = utf8.decode(frame);
              if (line == 'PONG') {
                awaitingPong = false;
              }
              mic.receive(line);
            }
          }
        } catch (_) {
          if (valid()) {
            _fail();
          }
        }
      }

      unawaited(listen());
      await mic.negotiate();
      if (!valid()) {
        return;
      }
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 25), (_) {
        if (!valid()) {
          return;
        }
        if (awaitingPong) {
          _fail();
          return;
        }
        awaitingPong = true;
        unawaited(tcp.send('PING'));
      });
    } catch (_) {
      if (valid()) {
        _fail();
      }
    } finally {
      if (valid()) {
        connecting = false;
        notifyListeners();
      }
    }
  }

  void _fail() {
    final wasConnected = hasBoard;
    _drop();
    _timer?.cancel();
    if (wasConnected) {
      foundName = null;
    }
    _timer = Timer.periodic(const Duration(seconds: 4), (_) {
      if (!connecting && !hasBoard) {
        _discover();
      }
    });
    _errorMessage =
        'Нет защищённой связи с ESP32. Проверь сеть, ключ и отключи другой канал управления.';
    notifyListeners();
  }

  void _drop() {
    ++_epoch;
    connecting = false;
    colors = null;
    microphone?.dispose();
    microphone = null;
    _tcp?.close();
    _tcp = null;
  }

  Future<void> reject() async {
    final name = foundName;
    _drop();
    notifyListeners();
    await keys.invokeMethod<void>('delete', {'id': 'pending/$name'});
  }

  Future<void> release() async {
    await microphone?.release();
    if (!_disposed) {
      stop();
    }
  }

  void _connectionEnded() {
    if (_session == null) return;
    _close();
    _errorMessage = 'Приём остановился. Проверьте Wi-Fi и запустите его снова.';
    notifyListeners();
  }

  void stop() {
    _close();
    notifyListeners();
  }

  void _close() {
    final session = _session;
    _session = null;
    _boardAddress = null;
    _timer?.cancel();
    foundName = null;
    _drop();
    unawaited(_subscription?.cancel());
    _subscription = null;
    session?.close();
  }

  @override
  void dispose() {
    _disposed = true;
    _close();
    super.dispose();
  }
}
