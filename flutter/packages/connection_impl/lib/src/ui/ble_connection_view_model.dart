import 'dart:async';
import 'dart:io';

import 'package:connection_api/connection_api.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:permission_handler/permission_handler.dart';

import 'ble_microphone.dart';
import 'ble_toy_transport.dart';
export 'ble_toy_transport.dart' show BleReplyFrames;
import 'plan_dispatch.dart';

class BleConnectionViewModel extends ChangeNotifier {
  static final _service = Uuid.parse('6e400001-b5a3-f393-e0a9-e50e24dcca9e');
  static final _rx = Uuid.parse('6e400002-b5a3-f393-e0a9-e50e24dcca9e');
  static final _tx = Uuid.parse('6e400003-b5a3-f393-e0a9-e50e24dcca9e');
  static const _android = MethodChannel('esp32toy/android');

  FlutterReactiveBle? _client;
  FlutterReactiveBle get _ble => _client ??= FlutterReactiveBle();
  late final _dispatch = PlanDispatch(notifyListeners);
  final _found = <String, ToyBleDevice>{};
  final _frames = BleReplyFrames();
  StreamSubscription<DiscoveredDevice>? _scan;
  StreamSubscription<ConnectionStateUpdate>? _link;
  StreamSubscription<List<int>>? _notifications;
  Timer? _scanTimer;
  Timer? _handshakeTimer;
  Future<bool>? _pingWrite;
  Completer<bool>? _connectionResult;
  int _generation = 0;
  bool _disposed = false;
  bool _searching = false;
  bool _ready = false;
  bool _scanNeedsLocation = false;

  ToyBleDevice? device;
  String? error;
  int? presses;
  BleMicrophone? microphone;

  void enableMicrophone() {
    unawaited(microphone?.enable());
  }

  bool get isScanning => _searching;
  bool get hasBoard => _ready;
  Future<bool> get planCompletion => _dispatch.completion;
  bool get isRunningPlan => _dispatch.isRunning;
  String? get planStatus => _dispatch.status;
  List<ToyBleDevice> get devices => List.unmodifiable(_found.values);

  Future<bool> _requestAccess() async {
    if (Platform.isIOS) return true;
    if (!Platform.isAndroid) return false;
    final sdk = await _android.invokeMethod<int>('sdkInt');
    if (sdk == null) return false;
    _scanNeedsLocation = sdk < 31;
    if (_scanNeedsLocation) {
      return (await Permission.locationWhenInUse.request()).isGranted;
    }
    final grants =
        await [Permission.bluetoothScan, Permission.bluetoothConnect].request();
    return grants.values.every((status) => status.isGranted);
  }

  Future<void> startScan() async {
    if (_searching || device != null || _disposed) return;
    _searching = true;
    error = null;
    _found.clear();
    final generation = ++_generation;
    notifyListeners();

    try {
      if (!await _requestAccess()) {
        _endScan(
          generation,
          'Разреши доступ к Bluetooth в настройках телефона.',
        );
        return;
      }
      if (generation != _generation) return;
      final status = await _ble.statusStream
          .firstWhere((status) => status != BleStatus.unknown)
          .timeout(const Duration(seconds: 8));
      if (generation != _generation) return;
      final locationOptional =
          !_scanNeedsLocation && status == BleStatus.locationServicesDisabled;
      if (status != BleStatus.ready && !locationOptional) {
        _endScan(
          generation,
          'Включи Bluetooth и проверь разрешения приложения.',
        );
        return;
      }
      _scan = _ble
          .scanForDevices(
            withServices: [_service],
            requireLocationServicesEnabled: _scanNeedsLocation,
          )
          .listen(
            (found) {
              if (generation != _generation) return;
              if (found.name.isNotEmpty && !found.name.startsWith('Toy-')) {
                return;
              }
              if (!_found.containsKey(found.id) ||
                  (_found[found.id]!.name.isEmpty && found.name.isNotEmpty)) {
                _found[found.id] = (id: found.id, name: found.name);
                notifyListeners();
              }
            },
            onError: (Object _) {
              _endScan(generation, 'Поиск по Bluetooth прервался.');
            },
          );
      _scanTimer = Timer(const Duration(seconds: 10), () {
        _endScan(generation, _found.isEmpty ? 'Игрушка не найдена.' : null);
      });
    } catch (_) {
      _endScan(generation, 'Bluetooth недоступен. Проверь настройки телефона.');
    }
  }

  void _stopScan() {
    _searching = false;
    _scanTimer?.cancel();
    _scanTimer = null;
    unawaited(_scan?.cancel());
    _scan = null;
  }

  void _endScan(int generation, String? message) {
    if (generation != _generation) return;
    _stopScan();
    error = message;
    notifyListeners();
  }

  Future<bool> connect(ToyBleDevice selected) async {
    if (device != null || _disposed) return false;
    _stopScan();
    final generation = ++_generation;
    final result = _connectionResult = Completer<bool>();
    device = selected;
    error = null;
    notifyListeners();
    try {
      final granted = await _requestAccess();
      if (generation != _generation) return false;
      if (!granted) {
        _lostLink(
          generation,
          'Разреши доступ к Bluetooth в настройках телефона.',
        );
        return false;
      }
      _link = _ble
          .connectToDevice(
            id: selected.id,
            servicesWithCharacteristicsToDiscover: {
              _service: [_rx, _tx],
            },
            connectionTimeout: const Duration(seconds: 10),
          )
          .listen(
            (event) {
              if (generation != _generation) return;
              if (event.connectionState == DeviceConnectionState.connected) {
                unawaited(_prepareLink(selected.id, generation));
              } else if (event.connectionState ==
                  DeviceConnectionState.disconnected) {
                _lostLink(generation);
              }
            },
            onError: (Object _) => _lostLink(generation),
            onDone: () => _lostLink(generation),
          );
    } catch (_) {
      _lostLink(generation);
    }
    return result.future;
  }

  QualifiedCharacteristic _characteristic(String deviceId, Uuid id) =>
      QualifiedCharacteristic(
        serviceId: _service,
        characteristicId: id,
        deviceId: deviceId,
      );

  Future<void> _prepareLink(String id, int generation) async {
    try {
      final mtu = await _ble
          .requestMtu(deviceId: id, mtu: 247)
          .timeout(const Duration(seconds: 2));
      if (generation != _generation) {
        return;
      }
      _limit = (mtu - 3).clamp(20, 244);
    } catch (_) {
      if (generation != _generation) {
        return;
      }
      _limit = 20;
    }
    _subscribe(id, generation);
  }

  int _limit = 20;
  int _chunk = 20;
  Future<bool> _queue = Future.value(true);
  void _subscribe(String deviceId, int generation) {
    if (_notifications != null) return;
    _notifications = _ble
        .subscribeToCharacteristic(_characteristic(deviceId, _tx))
        .listen(
          (bytes) {
            if (generation != _generation) return;
            bool changed = false;
            for (final line in _frames.add(bytes)) {
              if (line == 'ESP32 online' && !_ready) {
                changed = true;
                _chunk = 20;
                final mic =
                    microphone = BleMicrophone(
                      deviceId,
                      (message) async {
                        await _pingWrite;
                        return _writeLine(deviceId, generation, message);
                      },
                      name: device?.name,
                      onMtu: (n) => _chunk = (n - 3).clamp(20, _limit),
                    )..addListener(notifyListeners);
                mic.initialAuth = mic.enable(allowPairing: false);
                _ready = true;
                _handshakeTimer?.cancel();
                _connectionResult?.complete(true);
                _connectionResult = null;
              } else if (line.startsWith('Presses: ')) {
                changed = true;
                presses = int.tryParse(line.substring(9));
                microphone?.receive(line);
              } else if (line.startsWith('MIC ') ||
                  line.startsWith('PAIR ') ||
                  line.startsWith('AUTH ') ||
                  line.startsWith('NET ') ||
                  line.startsWith('VOL ') ||
                  line.startsWith('AUDIO ')) {
                microphone?.receive(line);
              } else {
                microphone?.receive(line);
                _dispatch.receive(line);
              }
            }
            if (changed) {
              notifyListeners();
            }
          },
          onError: (Object _) => _lostLink(generation),
          onDone: () => _lostLink(generation),
        );

    int attempts = 0;
    _handshakeTimer = Timer.periodic(const Duration(milliseconds: 650), (_) {
      if (generation != _generation || _ready) return;
      if (++attempts > 10) {
        _lostLink(generation);
      } else if (_pingWrite == null) {
        final write = _writeLine(deviceId, generation, 'PING');
        _pingWrite = write;
        unawaited(
          write.then((_) {
            if (identical(_pingWrite, write)) _pingWrite = null;
          }),
        );
      }
    });
  }

  Future<bool> _writeLine(String deviceId, int generation, String message) {
    return _queue = _queue.then((_) async {
      final ok = await _sendLine(deviceId, generation, message);
      if (!ok && generation == _generation) {
        _lostLink(generation);
      }
      return ok;
    });
  }

  Future<bool> _sendLine(String deviceId, int generation, String message) =>
      const BleToyTransport().sendLine(
        message,
        _chunk,
        () => generation == _generation,
        (bytes) => _ble.writeCharacteristicWithResponse(
          _characteristic(deviceId, _rx),
          value: bytes,
        ),
      );

  void runPlan(String name, List<List<String>> steps) {
    if (microphone?.v2 == true) {
      unawaited(microphone!.localPlan(steps));
      return;
    }
    final selected = device;
    if (!_ready || selected == null || microphone?.busy == true) return;
    final generation = _generation;
    unawaited(
      _dispatch.run(name, steps, (payload) async {
        await _pingWrite;
        final sent = await _writeLine(selected.id, generation, payload);
        // A partial frame must not be joined to the next command.
        if (!sent && generation == _generation) _lostLink(generation);
        return sent;
      }),
    );
  }

  void disconnect() {
    _close();
    _found.clear();
    error = null;
    notifyListeners();
  }

  void _lostLink(int generation, [String? message]) {
    if (generation != _generation) return;
    _close();
    error =
        message ?? 'Связь с игрушкой прервалась. Попробуй подключиться снова.';
    notifyListeners();
  }

  void _close() {
    ++_generation;
    _connectionResult?.complete(false);
    _connectionResult = null;
    _stopScan();
    _handshakeTimer?.cancel();
    _handshakeTimer = null;
    _pingWrite = null;
    unawaited(_notifications?.cancel());
    _notifications = null;
    unawaited(_link?.cancel());
    _link = null;
    microphone?.dispose();
    microphone = null;
    _frames.reset();
    _dispatch.reset();
    _ready = false;
    device = null;
    presses = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _close();
    super.dispose();
  }
}
