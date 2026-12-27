import 'dart:convert';
import 'dart:io';

import 'package:connection_api/connection_api.dart';

class UdpWifiReceiver implements ToyWifiReceiver {
  const UdpWifiReceiver({this.port = toyWifiUdpPort});

  final int port;

  @override
  Future<ToyWifiSession> open() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    final wifi = interfaces.where(
      (interface) =>
          interface.name.startsWith('wlan') || interface.name == 'en0',
    );
    final addresses = {
      for (final interface in wifi.isEmpty ? interfaces : wifi)
        for (final address in interface.addresses) address.address,
    };
    final socket = await RawDatagramSocket.bind(
      InternetAddress.anyIPv4,
      port,
      reuseAddress: false,
    );
    socket.broadcastEnabled = true;
    socket.writeEventsEnabled = false;
    return _UdpWifiSession(socket, List.unmodifiable(addresses));
  }
}

class _UdpWifiSession implements ToyWifiSession {
  _UdpWifiSession(this._socket, this.addresses);

  final RawDatagramSocket _socket;

  @override
  final List<String> addresses;

  @override
  int get port => _socket.port;

  @override
  Stream<ToyWifiPacket> get packets => _socket
      .where((event) => event == RawSocketEvent.read)
      .expand((_) => _receivedPackets());

  Iterable<ToyWifiPacket> _receivedPackets() sync* {
    while (true) {
      final datagram = _socket.receive();
      if (datagram == null) return;
      if (datagram.data.isEmpty) continue;
      yield (
        message: utf8.decode(datagram.data, allowMalformed: true),
        sender: datagram.address.address,
      );
    }
  }

  @override
  bool send(String message, String destination, int port) {
    final bytes = utf8.encode(message);
    try {
      return _socket.send(bytes, InternetAddress(destination), port) ==
          bytes.length;
    } on SocketException {
      return false;
    }
  }

  @override
  void close() => _socket.close();
}
