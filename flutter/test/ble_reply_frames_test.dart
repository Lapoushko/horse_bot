import 'dart:convert';

import 'package:connection_impl/connection_impl.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'assembles BLE notifications into complete lines and resets on reconnect',
    () {
      final frames = BleReplyFrames();
      expect(frames.add(utf8.encode('PLAN 123 ACK ')), isEmpty);
      expect(frames.add(utf8.encode('steps=2\nPLAN 123 PLAN')), [
        'PLAN 123 ACK steps=2',
      ]);
      expect(frames.add(utf8.encode(' DONE\nPresses: 1\n')), [
        'PLAN 123 PLAN DONE',
        'Presses: 1',
      ]);

      frames.add(utf8.encode('incomplete'));
      frames.reset();
      expect(frames.add(utf8.encode('ESP32 online\n')), ['ESP32 online']);
    },
  );

  test('drops an oversized frame without losing the next response', () {
    final frames = BleReplyFrames();
    expect(frames.add(List.filled(300, 65)), isEmpty);
    expect(frames.add(utf8.encode('\nESP32 online\n')), ['ESP32 online']);
  });
}
