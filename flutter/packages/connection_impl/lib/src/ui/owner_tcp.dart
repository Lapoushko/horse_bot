import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

Uint8List hashBytes(List<int> data) =>
    Uint8List.fromList(sha256.convert(data).bytes);
Uint8List derive(List<int> secret, List<int> transcript, String label) {
  final hk = HKDFKeyDerivator(SHA256Digest())..init(
    HkdfParameters(
      Uint8List.fromList(secret),
      32,
      hashBytes(transcript),
      ascii.encode('toy2/$label'),
    ),
  );
  final result = Uint8List(32);
  hk.deriveKey(null, 0, result, 0);
  return result;
}

String hexBytes(List<int> bytes) =>
    bytes.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
Uint8List unhex(String key) => Uint8List.fromList([
  for (int i = 0; i < key.length; i += 2)
    int.parse(key.substring(i, i + 2), radix: 16),
]);

class FrameCipher {
  FrameCipher(this.key);
  final Uint8List key;
  int _counter = 0;
  Uint8List process(bool encrypt, Uint8List input, Uint8List header) {
    if (++_counter > 0xffffffff) {
      throw const FormatException();
    }
    final nonce = ByteData(12)..setUint32(8, _counter);
    final cipher = GCMBlockCipher(AESEngine())..init(
      encrypt,
      AEADParameters(
        KeyParameter(key),
        128,
        nonce.buffer.asUint8List(),
        header,
      ),
    );
    return cipher.process(input);
  }

  Uint8List encode(String message) {
    final bytes = utf8.encode(message);
    if (bytes.isEmpty ||
        bytes.length > 511 ||
        message.contains(RegExp(r'[\r\n\x00]'))) {
      throw const FormatException();
    }
    return encodeBytes(bytes);
  }

  Uint8List encodeBytes(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > 511) throw const FormatException();
    final len = bytes.length + 16;
    final header = Uint8List.fromList([len >> 8, len & 255]);
    return Uint8List.fromList([...header, ...process(true, bytes, header)]);
  }
}

class WifiToyTransport {
  WifiToyTransport(this.socket) : reader = StreamIterator(socket) {
    socket.setOption(SocketOption.tcpNoDelay, true);
  }
  final Socket socket;
  final StreamIterator<Uint8List> reader;
  final pending = <int>[];
  late FrameCipher tx, rx;
  bool closed = false;
  Future<Uint8List> take(int count) async {
    while (pending.length < count) {
      if (!await reader.moveNext()) {
        throw const SocketException('EOF');
      }
      pending.addAll(reader.current);
    }
    final res = Uint8List.fromList(pending.sublist(0, count));
    pending.removeRange(0, count);
    return res;
  }

  Future<String> read() async => utf8.decode(await readFrame());
  Future<Uint8List> readFrame() async {
    final h = await take(2);
    final n = h[0] * 256 + h[1];
    if (n < 17 || n > 616) {
      throw const FormatException();
    }
    return rx.process(false, await take(n), h);
  }

  Future<bool> sendBinary(Uint8List data) async {
    if (closed) return false;
    try {
      socket.add(tx.encodeBytes(data));
      return true;
    } catch (_) {
      close();
      return false;
    }
  }

  Future<bool> send(String message) async {
    if (closed) {
      return false;
    }
    try {
      socket.add(tx.encode(message));
      return true;
    } catch (_) {
      close();
      return false;
    }
  }

  Future<void> login(
    String? owner,
    Future<void> Function(String) save,
    void Function(String) compare,
  ) async {
    final random = Random.secure();
    final seed = Uint8List.fromList(
      List.generate(32, (_) => random.nextInt(256)),
    );
    late List<int> secret, t;
    if (owner != null) {
      final hello = [65, ...seed];
      socket.add(hello);
      t = [...hello, ...await take(32)];
      secret = hashBytes(unhex(owner));
    } else {
      final curve = ECDomainParameters('prime256v1');
      final rng = FortunaRandom()..seed(KeyParameter(seed));
      final gen =
          ECKeyGenerator()
            ..init(ParametersWithRandom(ECKeyGeneratorParameters(curve), rng));
      final pair = gen.generateKeyPair();
      final x = (pair.publicKey as ECPublicKey).Q!.getEncoded(false);
      final hello = [80, ...hashBytes(x)];
      socket.add(hello);
      final y = await take(65);
      if (y.first != 4) {
        throw const FormatException();
      }
      final p = BigInt.parse(
        'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
        radix: 16,
      );
      final a = BigInt.parse(hexBytes(y.sublist(1, 33)), radix: 16);
      final b = BigInt.parse(hexBytes(y.sublist(33)), radix: 16);
      if (a >= p ||
          b >= p ||
          (b * b -
                      a * a * a +
                      BigInt.from(3) * a -
                      curve.curve.b!.toBigInteger()!) %
                  p !=
              BigInt.zero) {
        throw const FormatException();
      }
      final point = curve.curve.decodePoint(y)!;
      if (point.isInfinity || !(point * curve.n)!.isInfinity) {
        throw const FormatException();
      }
      final shared = (point * (pair.privateKey as ECPrivateKey).d!)!;
      secret = unhex(
        shared.x!.toBigInteger()!.toRadixString(16).padLeft(64, '0'),
      );
      socket.add(x);
      t = [...hello, ...y, ...x];
    }
    tx = FrameCipher(derive(secret, t, 'c2d'));
    rx = FrameCipher(derive(secret, t, 'd2c'));
    await send('OPEN');
    final result = await read();
    if (owner != null) {
      if (result != 'AUTH OK') {
        throw const FormatException();
      }
      return;
    }
    if (result != 'PAIR COMPARE') {
      throw const FormatException();
    }
    await save(hexBytes(derive(secret, t, 'owner')));
    final sas = derive(secret, t, 'sas');
    const colors = ['🔴', '🟢', '🔵', '⚪'];
    compare(
      [
        for (int i = 0; i < 10; i++)
          colors[(sas[i ~/ 4] >> (6 - 2 * (i % 4))) & 3],
      ].join(' '),
    );
    if (await read() != 'PAIR OK') {
      throw const FormatException();
    }
  }

  void close() {
    if (closed) {
      return;
    }
    closed = true;
    socket.destroy();
    unawaited(reader.cancel());
  }
}

typedef OwnerTcp = WifiToyTransport;
