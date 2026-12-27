enum ToyTransport {
  bluetooth('Bluetooth'),
  wifi('Wi-Fi');

  const ToyTransport(this.label);

  final String label;
}

typedef ToyDevice = ({String id, String name});
typedef ToyBleDevice = ToyDevice;

const toyWifiUdpPort = 4210;

typedef ToyWifiPacket = ({String message, String sender});

abstract interface class ToyWifiReceiver {
  Future<ToyWifiSession> open();
}

abstract interface class ToyWifiSession {
  int get port;
  List<String> get addresses;
  Stream<ToyWifiPacket> get packets;

  bool send(String message, String destination, int port);
  void close();
}
