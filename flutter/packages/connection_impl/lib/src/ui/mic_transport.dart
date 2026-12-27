import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:pointycastle/export.dart';
import 'owner_tcp.dart' show unhex;

class RawMicBuffer {
  RawMicBuffer(this.id, this.pcm);
  final int id;
  final Uint8List pcm;
  int offset = 0;
  int? remaining;
  bool add(Uint8List frame) {
    if (frame.length < 18 || frame[0] != 177) {
      throw const FormatException('MIC RAW: заголовок');
    }
    final h = ByteData.sublistView(frame);
    final n = h.getUint16(2, Endian.little);
    final left = frame[1];
    if (left > 5 ||
        (remaining != null && left != remaining! - 1) ||
        n < 2 ||
        n > 576 ||
        n.isOdd ||
        n + 16 != frame.length ||
        h.getUint32(4, Endian.little) != id ||
        h.getUint32(8, Endian.little) != offset ||
        h.getUint32(12, Endian.little) != pcm.length ||
        offset + n + 2 * left > pcm.length) {
      throw const FormatException(
        'MIC RAW: нарушены размер, порядок или ID кадра',
      );
    }
    pcm.setRange(offset, offset + n, frame, 16);
    offset += n;
    remaining = left == 0 ? null : left;
    return left == 0;
  }
}

class MicPackets {
  MicPackets(this.key, this.size);
  final Uint8List key;
  final int size;
  final _seen = <int>{};
  final _offsets = <int>{};
  (int, Uint8List)? decode(Uint8List data) {
    if (data.length < 26 || data.length > 1224 || data.length.isOdd) {
      return null;
    }
    final h = ByteData.sublistView(data);
    final seq = h.getUint32(0), off = h.getUint32(4);
    if (seq == 0 ||
        off >= size ||
        off % 1200 != 0 ||
        _seen.contains(seq) ||
        _offsets.contains(off) ||
        data.length != 24 + min(1200, size - off)) {
      return null;
    }
    final nonce = Uint8List(12)..setRange(8, 12, data);
    final cipher = GCMBlockCipher(AESEngine())..init(
      false,
      AEADParameters(
        KeyParameter(key),
        128,
        nonce,
        Uint8List.sublistView(data, 0, 8),
      ),
    );
    try {
      final bytes = cipher.process(Uint8List.sublistView(data, 8));
      _seen.add(seq);
      _offsets.add(off);
      return (off, bytes);
    } on InvalidCipherTextException {
      return null;
    }
  }
}

void _decrypt((SendPort, Uint8List, int) args) {
  final (out, key, size) = args;
  final packets = MicPackets(key, size);
  final input = ReceivePort();
  out.send(input.sendPort);
  input.listen((data) {
    if (data == null) {
      key.fillRange(0, key.length, 0);
      input.close();
      return;
    }
    final block = packets.decode(data as Uint8List);
    if (block != null) out.send(block);
  });
}

class MicTransfer {
  MicTransfer(this.id, this.pcm, this.send);
  final int id;
  final Uint8List pcm;
  final Future<bool> Function(String) send;
  final _events = StreamController<Object>.broadcast(sync: true);
  RawDatagramSocket? _socket;
  bool cancelled = false;
  int lost = 0, retries = 0;
  void receive(Object event) {
    if (!cancelled) _events.add(event);
  }

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    _socket?.close();
    unawaited(_events.close());
  }

  void check() {
    if (cancelled) throw const FormatException('Приём записи отменён');
  }

  Future<String> _ask(String command, bool Function(Object) accept) async {
    check();
    final result = Completer<String>();
    final sub = _events.stream.listen(
      (e) {
        if (result.isCompleted) return;
        if (e is String &&
            (e.startsWith('MIC ERR ') ||
                e.startsWith('ERR ') ||
                e == 'MIC EOF')) {
          result.complete(e);
          return;
        }
        try {
          if (accept(e)) result.complete(e is String ? e : 'RAW');
        } on FormatException catch (e) {
          result.complete(e.message);
        }
      },
      onDone: () {
        if (!result.isCompleted) result.complete('cancel');
      },
    );
    try {
      if (!await send(command)) {
        throw const FormatException('TCP: команда микрофона не отправлена');
      }
      final s = await result.future.timeout(
        const Duration(seconds: 2),
        onTimeout: () => 'timeout',
      );
      check();
      if (s == 'timeout') {
        throw const FormatException('TCP: нет подтверждения микрофона');
      }
      if (s.startsWith('MIC ERR ') ||
          s.startsWith('ERR ') ||
          s == 'MIC EOF' ||
          s.startsWith('MIC RAW:')) {
        throw FormatException(s);
      }
      return s;
    } finally {
      await sub.cancel();
    }
  }

  Future<void> raw() async {
    final buffer = RawMicBuffer(id, pcm);
    var busy = 0;
    while (buffer.offset < pcm.length) {
      try {
        await _ask(
          'MIC RAW $id ${buffer.offset} 6',
          (e) => e is Uint8List && buffer.add(e),
        );
        busy = 0;
      } on FormatException catch (e) {
        if (e.message != 'MIC ERR busy' || ++busy > 4) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 35));
      }
    }
  }

  Future<void> udp(InternetAddress peer) async {
    check();
    final socket =
        _socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final replies = ReceivePort();
    final ready = Completer<SendPort>();
    final received = <int>{};
    var changed = Completer<void>();
    SendPort? worker;
    Uint8List? key;
    bool opened = false;
    final sub = replies.listen((e) {
      if (e is SendPort) {
        ready.complete(e);
        return;
      }
      if (cancelled) return;
      final (pos, bytes) = e as (int, Uint8List);
      pcm.setRange(pos, pos + bytes.length, bytes);
      received.add(pos);
      if (!changed.isCompleted) changed.complete();
    });
    final listener = socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final d = socket.receive();
      if (d != null &&
          d.port == 4213 &&
          d.address == peer &&
          d.data.length <= 1224) {
        worker?.send(d.data);
      }
    }, onError: (Object _) {});
    final wake = _events.stream.listen(
      (_) {},
      onDone: () {
        if (!changed.isCompleted) changed.complete();
      },
    );
    try {
      final response = await _ask(
        'MIC UDP OPEN $id ${socket.port}',
        (e) => e is String && e.startsWith('MIC UDP READY $id '),
      );
      opened = true;
      final fields = response.split(' ');
      if (fields.length != 7 ||
          int.tryParse(fields[4]) != pcm.length ||
          fields[5] != '4213' ||
          !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(fields[6])) {
        throw const FormatException('MIC UDP: неверный READY');
      }
      key = unhex(fields[6]);
      await Isolate.spawn(_decrypt, (replies.sendPort, key, pcm.length));
      worker = await ready.future;
      key.fillRange(0, key.length, 0);
      Future<void> get(int off, int count) async {
        final watch = Stopwatch()..start();
        final sent = await _ask(
          'MIC UDP GET $id $off $count',
          (e) => e is String && e.startsWith('MIC UDP SENT $id '),
        );
        final f = sent.split(' ');
        final n = f.length == 6 ? int.tryParse(f[5]) : null;
        if (n == null ||
            n < 0 ||
            n > count ||
            int.tryParse(f[4]) != min(pcm.length, off + 1200 * n)) {
          throw const FormatException('MIC UDP: неверный SENT');
        }
        bool missing() => [
          for (int i = 0; i < count; i++) off + i * 1200,
        ].any((p) => !received.contains(p));
        while (missing()) {
          check();
          final ms = 300 - watch.elapsedMilliseconds;
          if (ms <= 0) break;
          changed = Completer<void>();
          await changed.future.timeout(
            Duration(milliseconds: ms),
            onTimeout: () {},
          );
        }
      }

      for (int off = 0; off < pcm.length; off += 4800) {
        final count = min(4, (pcm.length - off + 1199) ~/ 1200);
        await get(off, count);
        for (int i = 0; i < count; i++) {
          final pos = off + 1200 * i;
          for (int attempt = 0; !received.contains(pos); attempt++) {
            lost++;
            if (attempt >= 3) {
              throw FormatException('MIC UDP: не получен блок $pos');
            }
            retries++;
            await get(pos, 1);
          }
        }
      }
    } finally {
      worker?.send(null);
      key?.fillRange(0, 32, 0);
      socket.close();
      _socket = null;
      await listener.cancel();
      await sub.cancel();
      replies.close();
      await wake.cancel();
      if (opened && !cancelled) {
        await _ask('MIC UDP CLOSE', (e) => e == 'MIC UDP CLOSED');
      }
    }
    check();
  }
}
