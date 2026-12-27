import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:esp32_toy/board_recording.dart';
import 'package:esp32_toy/reply_audio.dart';
import 'package:profiles_api/profiles_api.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('Android voice is local to each profile and survives restart', () {
    final first = ToyProfile(
      id: 'one',
      name: 'A',
      voice: ToyVoice.soft,
      style: ConversationStyle.playful,
      commands: [],
    );
    final second = first.copyWith(systemVoice: 'ru-B');
    expect(ToyProfile.fromJson(first.toJson()).systemVoice, isNull);
    final saved = ToyProfile.fromJson(second.toJson());
    expect(saved.systemVoice, 'ru-B');
    expect(saved.style, ConversationStyle.playful);
  });
  test('Selected voice reaches synthesis and server WAV bypasses it', () async {
    const channel = MethodChannel('esp32toy/speech');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final wav = BoardRecording.analyze(Uint8List(320)).toWav();
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      expect(call.arguments, {'text': 'Привет', 'voice': 'ru-A'});
      return wav;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    expect(await replyAudio(null, 'Привет', voice: 'ru-A'), wav);
    expect(await replyAudio(wav, 'Привет', voice: 'ru-B'), wav);
    expect(calls, 1);
  });
}
