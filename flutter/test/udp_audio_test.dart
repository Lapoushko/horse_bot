import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:connection_impl/src/ui/udp_audio.dart';
import 'package:connection_impl/src/ui/owner_tcp.dart';
import 'package:connection_impl/src/ui/ble_microphone.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:esp32_toy/board_recording.dart';

void main() {
  test(
    'loopback UDP continues after PLAYING and waits for DONE after final ACK',
    () async {
      final receiver = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        4212,
      );
      addTearDown(receiver.close);
      late ToyConnectionController mic;
      final key = '0' * 64;
      mic = ToyConnectionController(
        'test',
        (s) async {
          switch (s) {
            case 'CAPS':
              mic.receive('CAPS 2 STREAM=1 WIN=8 BIN=480 UDP=1 VOL=1');
            case 'AUDIO STATUS':
              mic.receive('AUDIO idle volume=83 mode=dialog');
            case 'AUDIO VOLUME 75':
              mic.receive('AUDIO playing volume=75 mode=dialog');
            case 'REQUEST':
              mic.receive('TURN Q19');
            case 'STREAM Q19 BEGIN 4802 8192':
              mic.receive('STREAM ACK Q19 0 4802');
            case 'STREAM Q19 UDP':
              mic.receive('STREAM UDP 4212 $key');
            default:
              mic.receive('$s OK');
          }
          return true;
        },
        wifi: true,
        peer: InternetAddress.loopbackIPv4,
        binary: (_) async => false,
      );
      addTearDown(mic.dispose);
      await mic.negotiate();
      final gen = await mic.request();
      var next = 0;
      final ack = Completer<void>();
      final sub = receiver.listen((event) {
        if (event != RawSocketEvent.read) return;
        final packet = receiver.receive()!.data;
        expect(ByteData.sublistView(packet).getUint32(0), next);
        if (next == 0) {
          mic.receive('AUDIO PLAYING');
          mic.speaker.change(75);
          expect(mic.speaker.value, 75);
          mic.receive('VOL CHANGED 80');
          expect(mic.speaker.value, 80);
          expect(mic.turn, 'Q19');
        }
        next += packet.length - 20;
        if (next == 4800 || next == 4802) mic.receive('STREAM ACK Q19 $next 2');
        if (next == 4802) ack.complete();
      });
      addTearDown(sub.cancel);
      final result = mic.perform(gen, [], [
        BoardRecording.analyze(Uint8List(4802)).toWav(),
      ]);
      await ack.future.timeout(const Duration(seconds: 4));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(mic.busy, true);
      mic.receive('AUDIO DONE');
      await result;
      expect(mic.turn, isNull);
      expect(mic.metrics['Ошибка'], isNull);
    },
  );

  test('AES GCM matches Node vector with nonzero big endian offset', () {
    expect(
      hexBytes(
        UdpAudio.packet(Uint8List(32), 1200, Uint8List.fromList([1, 2])),
      ),
      '000004b07a1f6c8c25e304b54299c594b06bdcc771e1',
    );
    expect(
      () => UdpAudio.packet(Uint8List(32), 0, Uint8List(3)),
      throwsFormatException,
    );
  });
  for (final cancel in [true, false]) {
    test('partial ACK, loss, same ciphertext, cancellation=$cancel', () async {
      final lines = StreamController<String>.broadcast(sync: true);
      addTearDown(lines.close);
      final packets = <Uint8List>[];
      var retries = 0;
      final done = UdpAudio().upload(
        'M3',
        Uint8List(6002),
        InternetAddress.loopbackIPv4,
        lines.stream,
        (s) async {
          switch (s) {
            case 'STREAM M3 BEGIN 6002 8192':
              lines.add('STREAM ACK M3 0 4800');
            case 'STREAM M3 UDP':
              lines.add('STREAM UDP 4212 ${'0' * 64}');
            case 'STREAM M3 OFFSET':
              lines.add('STREAM ACK M3 1200 4800');
            default:
              fail(s);
          }
          return true;
        },
        () {},
        (r) => retries = r,
        testSink: (p) {
          packets.add(p);
          if (cancel) {
            lines.add('AUDIO STOPPED');
            return;
          }
          if (packets.length == 1) {
            lines.add('AUDIO PLAYING');
            lines.add('STREAM ACK M2 6002 0');
          }
          if (packets.length == 4) {
            lines.add('STREAM ACK M3 1200 4800');
          }
          if (packets.length == 8) {
            lines.add('STREAM BUFFERING');
          }
          if (packets.length == 12) {
            lines.add('STREAM ACK M3 6000 2');
            lines.add('STREAM ACK M3 1200 4800');
          }
          if (packets.length == 13) {
            lines.add('STREAM ACK M3 6002 0');
          }
        },
      );
      if (cancel) {
        await expectLater(done, throwsFormatException);
        expect(packets.length, 1);
        return;
      }
      await done;
      expect(packets.length, 13);
      expect(packets[1], same(packets[4]));
      expect(packets[4], same(packets[8]));
      expect(retries, 7);
      expect(packets.last.length, 22);
    });
  }
  test('UDP requires WiFi and capability', () async {
    for (final supported in [true, false]) {
      late ToyConnectionController mic;
      mic = ToyConnectionController(
        'test',
        (s) async {
          mic.receive(
            s == 'CAPS'
                ? 'CAPS 2 STREAM=1 WIN=8 BIN=480 UDP=${supported ? '1' : '0'}'
                : '$s OK',
          );
          return true;
        },
        wifi: true,
        peer: InternetAddress.loopbackIPv4,
        binary: (_) async => true,
      );
      addTearDown(mic.dispose);
      await mic.negotiate();
      expect(mic.streaming, true);
      expect(mic.udp, supported);
    }
  });
}
