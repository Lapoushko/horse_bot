import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:pointycastle/export.dart';
import 'owner_tcp.dart' show unhex;

const _block = 1200;

// Only copies owned by the worker cross the isolate boundary.
Future<List<Uint8List>> _batch(Uint8List key, Uint8List bytes, int base) =>
    Isolate.run(() {
      try {
        return [
          for (int pos = 0; pos < bytes.length; pos += _block)
            UdpAudio.packet(
              key,
              base + pos,
              Uint8List.sublistView(
                bytes,
                pos,
                min(bytes.length, pos + _block),
              ),
            ),
        ];
      } finally {
        key.fillRange(0, key.length, 0);
        bytes.fillRange(0, bytes.length, 0);
      }
    });

class UdpAudio {
  static Uint8List packet(Uint8List key, int offset, Uint8List pcm) {
    if (key.length != 32 ||
        offset < 0 ||
        offset % _block != 0 ||
        pcm.isEmpty ||
        pcm.length.isOdd ||
        pcm.length > _block ||
        offset + pcm.length > 960000) {
      throw const FormatException('Неверные границы UDP блока.');
    }
    final nonce = Uint8List(12);
    ByteData.sublistView(nonce).setUint32(8, offset);
    final aad = Uint8List.sublistView(nonce, 8);
    final aes = GCMBlockCipher(AESEngine())
      ..init(true, AEADParameters(KeyParameter(key), 128, nonce, aad));
    return Uint8List.fromList([...aad, ...aes.process(pcm)]);
  }

  Future<void> upload(
    String turn,
    Uint8List pcm,
    InternetAddress peer,
    Stream<String> lines,
    Future<bool> Function(String) send,
    void Function() check,
    void Function(int) retry, {
    void Function(Uint8List)? testSink,
  }) async {
    final size = pcm.length;
    if (size < 2 || size.isOdd || size > 960000) {
      throw const FormatException('Недопустимый размер PCM.');
    }
    final timer = Stopwatch()..start();
    var progress = 0, next = 0, credit = 0, sent = 0, retries = 0;
    var phase = 'BEGIN';
    String? failure;
    Uint8List? key;
    RawDatagramSocket? socket;
    final packets = <Uint8List>[];
    var signal = Completer<void>();
    void wake() {
      if (!signal.isCompleted) signal.complete();
    }

    void fail(String reason) {
      failure ??= reason;
      wake();
    }

    void guard() {
      if (failure != null) throw FormatException(failure!);
      check();
      if (timer.elapsedMilliseconds - progress >= 11500) {
        throw FormatException(
          'UDP $phase: нет прогресса на $next из $size байт.',
        );
      }
    }

    final sub = lines.listen(
      (s) {
        if (s.startsWith('STREAM ACK $turn ') && phase != 'UDP') {
          final f = s.split(' ');
          final n = f.length == 5 ? int.tryParse(f[3]) : null;
          final c = f.length == 5 ? int.tryParse(f[4]) : null;
          if (n == null ||
              c == null ||
              n < 0 ||
              n > sent ||
              (n != size && n % _block != 0) ||
              c < 0 ||
              c > 65536) {
            fail('Некорректное смещение или кредит STREAM ACK.');
            return;
          }
          if (n < next) return;
          if (n > next) progress = timer.elapsedMilliseconds;
          next = n;
          credit = c;
          wake();
        } else if (phase == 'UDP' &&
            key == null &&
            s.startsWith('STREAM UDP ')) {
          final match = RegExp(
            r'^STREAM UDP 4212 ([a-fA-F0-9]{64})$',
          ).firstMatch(s);
          if (match == null) {
            fail('Неверный ответ STREAM UDP.');
            return;
          }
          key = unhex(match[1]!);
          wake();
        } else if (RegExp(
          r'^(?:(?:STREAM |AUDIO )?ERR [a-zA-Z_]+|AUDIO (?:STOPPED|TIMEOUT))$',
        ).hasMatch(s)) {
          fail(s);
        } else if (s.startsWith('TURN ') || s.startsWith('MIC recording')) {
          fail('Начат новый запрос.');
        }
      },
      onDone: () => fail('TCP отключён во время UDP.'),
      onError: (Object _) => fail('Ошибка TCP.'),
    );
    Future<void> command(String suffix) async {
      guard();
      if (!await send(
        'STREAM $turn $suffix',
      ).timeout(const Duration(seconds: 3))) {
        throw FormatException('TCP: не отправлена команда $phase.');
      }
      guard();
    }

    Future<void> wait(int ms) async {
      await signal.future.timeout(Duration(milliseconds: ms));
      guard();
    }

    try {
      await command('BEGIN $size 8192');
      await wait(3000);
      phase = 'UDP';
      signal = Completer<void>();
      await command('UDP');
      await wait(3000);
      if (testSink == null) {
        socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      }
      phase = 'DATA';
      while (next < size) {
        guard();
        signal = Completer<void>();
        if (credit < min(_block, size - next)) {
          await Future<void>.delayed(const Duration(milliseconds: 35));
          await command('OFFSET');
        } else {
          final start = next;
          final end = min(size, start + min(credit, 4 * _block));
          if (packets.length * _block < end) {
            final base = packets.length * _block;
            packets.addAll(
              await _batch(
                Uint8List.fromList(key!),
                pcm.sublist(base, min(size, base + 32 * _block)),
                base,
              ),
            );
          }
          for (int pos = start; pos < end; pos += _block) {
            guard();
            if (signal.isCompleted || min(size, pos + _block) > end) break;
            final data = packets[pos ~/ _block];
            if (pos < sent) retry(++retries);
            sent = max(sent, min(size, pos + _block));
            if (testSink != null) {
              testSink(data);
            } else if (socket!.send(data, peer, 4212) == 0) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        }
        try {
          await wait(300);
        } on TimeoutException {
          await command('OFFSET');
          try {
            await wait(300);
          } on TimeoutException {
            guard();
          }
        }
      }
    } on SocketException catch (e) {
      throw FormatException('UDP $phase: ${e.message}');
    } on TimeoutException {
      throw FormatException('TCP: нет подтверждения STREAM $phase.');
    } finally {
      socket?.close();
      key?.fillRange(0, 32, 0);
      key = null;
      packets.clear();
      await sub.cancel();
    }
  }
}
