import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

class VoiceStream {
  static int crc32(Uint8List data) {
    var crc = 0xffffffff;
    for (final byte in data) {
      crc ^= byte;
      for (var bit = 0; bit < 8; bit++) {
        crc = (crc >>> 1) ^ ((crc & 1) == 1 ? 0xedb88320 : 0);
      }
    }
    return crc ^ 0xffffffff;
  }

  static Uint8List frame(String turn, int offset, Uint8List bytes) {
    final header =
        ByteData(14)
          ..setUint8(0, 0xa1)
          ..setUint8(1, turn.codeUnitAt(0))
          ..setUint32(2, int.parse(turn.substring(1)), Endian.little)
          ..setUint32(6, offset, Endian.little)
          ..setUint32(10, crc32(bytes), Endian.little);
    return Uint8List.fromList([...header.buffer.asUint8List(), ...bytes]);
  }

  Future<String> upload(
    String turn,
    Uint8List pcm,
    Stream<String> lines,
    Future<bool> Function(String) send,
    Future<bool> Function(Uint8List)? binary,
    void Function() check,
    void Function(String) report,
  ) async {
    final watch = Stopwatch()..start();
    int? playing;
    var offset = 0, credit = 0, progress = 0;
    String? failure;
    var ack = Completer<void>();
    final sub = lines.listen((line) {
      if (line == 'AUDIO PLAYING') playing ??= watch.elapsedMilliseconds;
      if (line == 'STREAM BUFFERING') report('Пополняю буфер ESP32…');
      if (line.startsWith('STREAM ACK $turn ')) {
        final fields = line.split(' ');
        final next = fields.length == 5 ? int.tryParse(fields[3]) : null;
        final free = fields.length == 5 ? int.tryParse(fields[4]) : null;
        if (next == null ||
            free == null ||
            next < 0 ||
            next > pcm.length ||
            next.isOdd ||
            free < 0 ||
            free > 65536) {
          failure = 'Неверный ACK потока.';
        } else {
          if (next < offset) return;
          if (next > offset) progress = watch.elapsedMilliseconds;
          offset = next;
          credit = free;
        }
      } else if (line.startsWith('STREAM ERR') ||
          line.startsWith('AUDIO ERR') ||
          line == 'AUDIO STOPPED' ||
          line == 'AUDIO TIMEOUT') {
        failure = line;
      } else {
        return;
      }
      if (!ack.isCompleted) ack.complete();
    });
    try {
      check();
      final size = pcm.length;
      if (!await send('STREAM $turn BEGIN $size 8192')) {
        throw const FormatException();
      }
      final limit = binary == null ? 300 : 480;
      while (true) {
        try {
          await ack.future.timeout(const Duration(seconds: 3));
        } on TimeoutException {
          check();
          if (!await send('STREAM $turn OFFSET')) throw const FormatException();
          await ack.future.timeout(const Duration(seconds: 3));
        }
        check();
        if (failure != null || watch.elapsedMilliseconds - progress > 11500) {
          throw FormatException(failure ?? 'Поток остановлен без прогресса.');
        }
        if (offset == size) break;
        ack = Completer<void>();
        if (credit < min(480, size - offset)) {
          await Future<void>.delayed(const Duration(milliseconds: 35));
          check();
          if (!await send('STREAM $turn OFFSET')) throw const FormatException();
          continue;
        }
        var cursor = offset;
        final start = offset;
        final end = min(size, start + credit);
        for (var i = 0; i < 8 && cursor < end; i++) {
          check();
          if (failure != null || ack.isCompleted) break;
          final block = Uint8List.sublistView(
            pcm,
            cursor,
            min(end, cursor + limit),
          );
          final crc = crc32(block).toRadixString(16).padLeft(8, '0');
          final encoded = binary == null ? base64Encode(block) : '';
          final sent =
              binary == null
                  ? await send('STREAM $turn DATA $cursor $crc $encoded')
                  : await binary(frame(turn, cursor, block));
          if (!sent) throw const FormatException();
          cursor += block.length;
        }
      }
      final elapsed = max(1, watch.elapsedMilliseconds);
      final rate = (size / elapsed).toStringAsFixed(1);
      final launch = playing == null ? '' : ' · запуск $playing мс';
      return 'Поток · $rate кБ/с · $elapsed мс$launch';
    } finally {
      await sub.cancel();
    }
  }
}
