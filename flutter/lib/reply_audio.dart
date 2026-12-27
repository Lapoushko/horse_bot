import 'dart:typed_data' show Endian;
import 'package:flutter/services.dart';
import 'board_recording.dart';

Future<Uint8List> replyAudio(
  List<int>? wav,
  String? text, {
  String? voice,
}) async {
  if (wav != null) {
    return normalizeVoice(Uint8List.fromList(wav));
  }
  try {
    final bytes = await const MethodChannel(
      'esp32toy/speech',
    ).invokeMethod<Uint8List>('speak', {'text': text, 'voice': voice});
    if (bytes != null) {
      return normalizeVoice(bytes);
    }
  } on FormatException {
    rethrow;
  } catch (_) {}
  throw const FormatException(
    'Не удалось создать речь. Проверь русский голос синтезатора Android.',
  );
}

Uint8List normalizeVoice(Uint8List bytes) {
  const error = FormatException('Нужен WAV PCM16 до 30 секунд.');
  final b = ByteData.sublistView(bytes);
  const le = Endian.little;
  int u(int i) => b.getUint32(i, le);
  String tag(int i) => String.fromCharCodes(bytes, i, i + 4);
  if (bytes.length < 44 ||
      tag(0) != 'RIFF' ||
      tag(8) != 'WAVE' ||
      u(4) != bytes.length - 8) {
    throw error;
  }
  int rate = 0, channels = 0;
  for (int i = 12; i + 8 <= bytes.length;) {
    final size = u(i + 4), start = i + 8;
    if (start + size > bytes.length) {
      throw error;
    }
    if (tag(i) == 'fmt ') {
      if (size < 16 ||
          b.getUint16(start, le) != 1 ||
          b.getUint16(start + 14, le) != 16) {
        throw error;
      }
      channels = b.getUint16(start + 2, le);
      rate = u(start + 4);
    }
    if (tag(i) == 'data') {
      if (rate < 8000 ||
          rate > 192000 ||
          channels < 1 ||
          channels > 2 ||
          size % (2 * channels) != 0) {
        throw error;
      }
      final n = size ~/ (2 * channels);
      if (n == 0 || n > 30 * rate) {
        throw error;
      }
      double sample(int index) {
        final offset = start + index * channels * 2;
        final left = b.getInt16(offset, le);
        return channels == 1
            ? left.toDouble()
            : (left + b.getInt16(offset + 2, le)) / 2;
      }

      final count = (n * 16000 / rate).ceil();
      final out = ByteData(count * 2);
      for (int j = 0; j < count; j++) {
        final pos = j * rate / 16000;
        final k = pos.floor();
        final x = sample(k);
        final y = k + 1 < n ? sample(k + 1) : x;
        out.setInt16(j * 2, (x + (y - x) * (pos - k)).round(), le);
      }
      return BoardRecording.analyze(out.buffer.asUint8List()).toWav();
    }
    i = start + size + size % 2;
  }
  throw error;
}
