import 'dart:async';
import 'dart:typed_data';
import 'package:connection_impl/src/ui/voice_stream.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('STREAM 1 matches firmware CRC and TCP vector', () {
    expect(VoiceStream.frame('Q1', 0, Uint8List(2)), [
      161,
      81,
      1,
      0,
      0,
      0,
      0,
      0,
      0,
      0,
      255,
      18,
      217,
      65,
      0,
      0,
    ]);
  });
  test('BLE stream waits for window ACK and sends short tail', () async {
    final lines = StreamController<String>.broadcast(sync: true);
    addTearDown(lines.close);
    final sent = <String>[];
    await VoiceStream().upload(
      'M3',
      Uint8List(2402),
      lines.stream,
      (s) async {
        sent.add(s);
        if (sent.length == 1) lines.add('STREAM ACK M3 0 2402');
        if (sent.length == 8) lines.add('STREAM ACK M3 2100 302');
        if (sent.length == 9) lines.add('STREAM ACK M3 2400 2');
        if (sent.length == 10) lines.add('STREAM ACK M3 2402 0');
        return true;
      },
      null,
      () {},
      (_) {},
    );
    expect(sent.last, 'STREAM M3 DATA 2400 41d912ff AAA=');
  });
}
