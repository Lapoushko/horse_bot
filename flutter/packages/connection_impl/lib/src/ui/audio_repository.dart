import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class AudioTransfer {
  const AudioTransfer(this.turn, this.slot, this.wav);
  final String turn;
  final int slot;
  final Uint8List wav;
}

class AudioRepository {
  const AudioRepository();
  static const maxVoiceBytes = 960044;

  Future<void> upload({
    required AudioTransfer transfer,
    required Future<String> Function(String, bool Function(String)) exchange,
    required void Function() check,
    required void Function(String) report,
  }) async {
    final AudioTransfer(:turn, :slot, :wav) = transfer;
    final prefix = 'WAV $turn';
    Future<String> wavCmd(String cmd) async {
      check();
      final line = await exchange(
        '$prefix $cmd',
        (s) =>
            s.startsWith('WAV ') ||
            s.startsWith('ERR ') ||
            s == 'AUDIO STOPPED' ||
            s == 'AUDIO TIMEOUT',
      );
      if (!line.startsWith('WAV ACK ') && !line.startsWith('WAV READY ')) {
        throw const FormatException('Плата отклонила звук.');
      }
      return line;
    }

    final size = wav.length, sha = sha256.convert(wav);
    if (size < 46 ||
        size > maxVoiceBytes ||
        await wavCmd('BEGIN $slot $size $sha') != 'WAV ACK 0') {
      throw const FormatException('Ошибка начала передачи WAV.');
    }
    int offset = 0, retries = 0, progress = -1;
    while (offset < size) {
      final limit = min(size, offset + 300);
      final data = base64Encode(wav.sublist(offset, limit));
      String ack;
      try {
        ack = await wavCmd('DATA $offset $data');
      } on TimeoutException {
        ack = await wavCmd('OFFSET');
      }
      final next = int.tryParse(ack.split(' ').last);
      if (!ack.startsWith('WAV ACK ') ||
          next == null ||
          next > limit ||
          next < 0 ||
          (next <= offset && ++retries > 2)) {
        throw const FormatException('Неверное подтверждение WAV.');
      }
      offset = next;
      final percent = offset * 100 ~/ size;
      if (percent >= progress + 5) {
        progress = percent;
        report('Передаю голос на ESP32 · $percent%');
      }
    }
    if (await wavCmd('END') != 'WAV READY $slot') {
      throw const FormatException('ESP32 не подтвердила файл.');
    }
  }
}
