import 'dart:convert';

import 'package:connection_impl/connection_impl.dart';
import 'package:esp32_toy/board_recording.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('distinguishes flat audio and preserves samples for playback', () {
    final flat = BoardRecording.analyze(Uint8List.fromList([128, 0, 128, 0]));
    expect(flat.isFlat, isTrue);
    final pcm = Uint8List.fromList([0, 64, 0, 192]);
    final recording = BoardRecording.analyze(pcm);
    expect(recording.peak, 16384);
    expect(recording.dbfs, closeTo(-6.02, 0.01));
    expect(recording.seconds, 2 / 16000);
    expect(BleMicrophone.pcmFromWav(recording.toWav(), pcm.length), pcm);
  });

  test(
    'gets ordered PCM blocks over Bluetooth without requesting a Wi-Fi file',
    () async {
      const keys = MethodChannel('esp32toy/owner_keys');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        keys,
        (call) async => List.filled(64, 'a').join(),
      );
      addTearDown(() => messenger.setMockMethodCallHandler(keys, null));
      late final BleMicrophone mic;
      final commands = <String>[];
      mic = BleMicrophone('device-id', (command) async {
        commands.add(command);
        mic.receive(switch (command) {
          'PAIR STATUS' => 'PAIR LINKED',
          'AUTH' => 'AUTH READY',
          _ when command.startsWith('AUTH KEY ') => 'AUTH OK',
          'AUDIO DIALOG' => 'AUDIO ERR command',
          'CAPS' => 'ERR command',
          'MIC ARM' =>
            'MIC idle id=0 armed=1 rate=16000 samples=0 capacity=16000',
          'MIC READ 9 0' => 'MIC DATA 9 0 ${base64Encode([1, 0, 2, 0])}',
          'MIC READ 9 2' => 'MIC DATA 9 2 ${base64Encode([3, 0])}',
          _ => 'MIC ERR invalid_or_busy',
        });
        return true;
      })..downloadOverWifi = false;
      addTearDown(mic.dispose);
      await mic.enable(allowPairing: false);
      final recording = mic.recordings.first;
      mic.receive('MIC ready id=9 armed=1 rate=16000 samples=3 capacity=16000');
      expect(await recording.timeout(const Duration(seconds: 5)), [
        1,
        0,
        2,
        0,
        3,
        0,
      ]);
      expect(commands.skip(6), ['MIC READ 9 0', 'MIC READ 9 2']);
    },
  );
}
