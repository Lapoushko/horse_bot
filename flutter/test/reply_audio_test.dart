import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:esp32_toy/board_recording.dart';
import 'package:esp32_toy/reply_audio.dart';
import 'package:esp32_toy/phrase_resolver.dart';
import 'package:connection_impl/src/ui/plan_dispatch.dart';
import 'dart:convert';

void main() {
  test('Do not repeat the transcript for silent actions', () {
    final reply = CloudPhraseResolver.decodeReply({
      'status': 'execute',
      'steps': [
        ['blink'],
      ],
      'say': null,
      'text': 'Мигни',
    }, 'Мигни');
    expect(reply.spokenText, isNull);
  });
  test('Resample Android PCM to ESP32 WAV', () {
    final wav = BoardRecording.analyze(Uint8List(48000)).toWav();
    ByteData.sublistView(wav).setUint32(24, 24000, Endian.little);
    expect(normalizeVoice(wav).length, 32044);
    expect(() => normalizeVoice(wav.sublist(1)), throwsFormatException);
  });
  test('Speech between two movement blocks', () {
    final reply = CloudPhraseResolver.decodeReply({
      'status': 'execute',
      'steps': [
        ['blink'],
        ['say'],
        ['dance'],
      ],
      'say': 'Привет',
    }, 'тест');
    expect(reply.speechAfter, 1);
    expect(reply.plan!.steps.length, 2);
    expect(reply.spokenText, 'Привет');
  });
  test('Only matching DONE releases the next block', () async {
    final dispatch = PlanDispatch(() {});
    int? id;
    await dispatch.run(
      'test',
      [
        ['blink'],
      ],
      (s) {
        id = jsonDecode(s)['id'] as int;
        return true;
      },
    );
    final done = dispatch.completion;
    dispatch.receive('PLAN 0 PLAN DONE');
    expect(dispatch.isRunning, isTrue);
    dispatch.receive('PLAN $id PLAN DONE');
    expect(await done, isTrue);
  });
}
