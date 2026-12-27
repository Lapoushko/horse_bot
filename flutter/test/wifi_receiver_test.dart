import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connection_api/connection_api.dart';
import 'package:connection_impl/connection_impl.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('receives UTF-8 packets and allows the port to be reopened', () async {
    final session = await const UdpWifiReceiver(port: 0).open();
    addTearDown(session.close);
    final port = session.port;
    final sender = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(sender.close);

    final packets = session.packets
        .take(2)
        .toList()
        .timeout(const Duration(seconds: 5));
    const blinkPlan = '{"steps":[["blink"]]}';
    final command = sender
        .where((event) => event == RawSocketEvent.read)
        .map((_) => sender.receive()!)
        .first
        .timeout(const Duration(seconds: 5));
    expect(session.send(blinkPlan, '127.0.0.1', sender.port), isTrue);
    sender.send(utf8.encode('Presses: 1'), InternetAddress.loopbackIPv4, port);
    sender.send(utf8.encode('Нажатие 2'), InternetAddress.loopbackIPv4, port);

    final received = await command;
    expect(utf8.decode(received.data), blinkPlan);
    expect(received.port, port);

    expect(await packets, [
      (message: 'Presses: 1', sender: '127.0.0.1'),
      (message: 'Нажатие 2', sender: '127.0.0.1'),
    ]);

    session.close();
    final restarted = await UdpWifiReceiver(port: port).open();
    addTearDown(restarted.close);
    expect(restarted.port, port);
  });

  test('Discovery cannot authorize unsigned UDP plans', () async {
    final session = _TestWifiSession();
    final vm = WifiReceiveViewModel(_TestWifiReceiver(session));
    addTearDown(vm.dispose);
    await vm.start();
    expect(session.command, 'DISCOVER 2');
    session.receive('ESP32 online');
    expect(vm.hasBoard, isFalse);
    vm.runPlan('test', [
      ['blink'],
    ]);
    expect(session.command, 'DISCOVER 2');
  });
}

class _TestWifiReceiver implements ToyWifiReceiver {
  const _TestWifiReceiver(this.session);

  final ToyWifiSession session;

  @override
  Future<ToyWifiSession> open() async => session;
}

class _TestWifiSession implements ToyWifiSession {
  final _incoming = StreamController<ToyWifiPacket>(sync: true);
  String? command;
  String? destination;
  int? destinationPort;

  @override
  int get port => toyWifiUdpPort;

  @override
  List<String> get addresses => ['192.168.1.43'];

  @override
  Stream<ToyWifiPacket> get packets => _incoming.stream;

  void receive(String message, {String sender = '192.168.1.42'}) {
    _incoming.add((message: message, sender: sender));
  }

  @override
  bool send(String message, String destination, int port) {
    command = message;
    this.destination = destination;
    destinationPort = port;
    return true;
  }

  @override
  void close() {
    unawaited(_incoming.close());
  }
}
