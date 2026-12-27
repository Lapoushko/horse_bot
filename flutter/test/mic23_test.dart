import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:connection_impl/src/ui/mic_transport.dart';
import 'package:connection_impl/src/ui/owner_tcp.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List frame(int pos, int left) {
  final data = Uint8List(18);
  ByteData.sublistView(data)
    ..setUint8(0, 177)
    ..setUint8(1, left)
    ..setUint16(2, 2, Endian.little)
    ..setUint32(4, 7, Endian.little)
    ..setUint32(8, pos, Endian.little)
    ..setUint32(12, 6, Endian.little);
  data[16] = 255 - pos;
  return data;
}

void main() {
  test('MUDP Node vector, bad tag, duplicate, malformed length', () {
    final packet = unhex(
      '00000001000004b028c315743bc5a5e3a3cabcad7aec56550667',
    );
    final receiver = MicPackets(Uint8List(32), 1202);
    expect(receiver.decode(Uint8List.fromList(packet)..[8] ^= 1), isNull);
    expect(receiver.decode(packet.sublist(1)), isNull);
    expect(receiver.decode(packet)!.$2, [1, 2]);
    expect(receiver.decode(packet), isNull);
  });
  test('RAW validates boundaries, order, record and remaining frames', () {
    final buf = RawMicBuffer(7, Uint8List(6));
    for (final f in [
      frame(2, 0),
      frame(0, 6),
      frame(0, 0)..[4] = 8,
      frame(0, 0)..[12] = 4,
      frame(0, 0)..[2] = 3,
    ]) {
      expect(() => buf.add(f), throwsFormatException);
    }
    expect(buf.add(frame(0, 2)), false);
    expect(() => buf.add(frame(2, 0)), throwsFormatException);
  });
  test('RAW busy and two groups', () async {
    final pcm = Uint8List(6);
    late MicTransfer t;
    final commands = <String>[];
    t = MicTransfer(7, pcm, (s) async {
      commands.add(s);
      if (commands.length == 1) {
        t.receive('MIC ERR busy');
      } else if (commands.length == 2) {
        t.receive(frame(0, 1));
        t.receive(frame(2, 0));
      } else {
        t.receive(frame(4, 0));
      }
      return true;
    });
    addTearDown(t.cancel);
    await t.raw();
    expect(commands, ['MIC RAW 7 0 6', 'MIC RAW 7 0 6', 'MIC RAW 7 4 6']);
    expect(pcm, [255, 0, 253, 0, 251, 0]);
  });
  for (final cancel in [true, false]) {
    test(
      'MUDP loopback reordered before SENT, duplicate and selective retry, cancel=$cancel',
      () async {
        final host = InternetAddress.loopbackIPv4;
        final socket = await RawDatagramSocket.bind(host, 4213);
        addTearDown(socket.close);
        final pcm = Uint8List(2402);
        final cipher = FrameCipher(Uint8List(32));
        int seq = 0, port = 0;
        void emit(int off) {
          final h =
              ByteData(8)
                ..setUint32(0, ++seq)
                ..setUint32(4, off);
          final aad = h.buffer.asUint8List();
          final data = Uint8List(off == 2400 ? 2 : 1200)..[0] = 1 + off ~/ 1200;
          socket.send([...aad, ...cipher.process(true, data, aad)], host, port);
        }

        late MicTransfer t;
        var closed = false;
        t = MicTransfer(7, pcm, (s) async {
          if (s.startsWith('MIC UDP OPEN 7 ')) {
            port = int.parse(s.split(' ').last);
            t.receive('MIC UDP READY 7 2402 4213 ${'0' * 64}');
          } else if (s == 'MIC UDP GET 7 0 3') {
            if (cancel) {
              scheduleMicrotask(t.cancel);
              return true;
            }
            emit(2400);
            emit(0);
            emit(0);
            await Future<void>.delayed(const Duration(milliseconds: 20));
            t.receive('MIC UDP SENT 7 2402 3');
          } else if (s == 'MIC UDP GET 7 1200 1') {
            emit(1200);
            t.receive('MIC UDP SENT 7 2400 1');
          } else if (s == 'MIC UDP CLOSE') {
            closed = true;
            t.receive('MIC UDP CLOSED');
          } else {
            fail(s);
          }
          return true;
        });
        addTearDown(t.cancel);
        if (cancel) {
          await expectLater(t.udp(host), throwsFormatException);
          return;
        }
        await t.udp(host);
        expect([pcm[0], pcm[1200], pcm[2400]], [1, 2, 3]);
        expect(t.retries, 1);
        expect(closed, true);
      },
    );
  }
}
