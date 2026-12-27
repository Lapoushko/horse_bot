import 'dart:convert';
import 'dart:math';

class BleToyTransport {
  const BleToyTransport();

  Future<bool> sendLine(
    String message,
    int chunkSize,
    bool Function() connected,
    Future<void> Function(List<int>) write,
  ) async {
    final bytes = utf8.encode('$message\n');
    try {
      for (var start = 0; start < bytes.length; start += chunkSize) {
        if (!connected()) return false;
        await write(
          bytes.sublist(start, min(start + chunkSize, bytes.length)),
        ).timeout(const Duration(seconds: 3));
      }
      return connected();
    } catch (_) {
      return false;
    }
  }
}

class BleReplyFrames {
  final _buffer = <int>[];
  bool _overflow = false;

  List<String> add(List<int> bytes) {
    final lines = <String>[];
    for (final byte in bytes) {
      if (byte == 10) {
        if (!_overflow && _buffer.isNotEmpty) {
          lines.add(utf8.decode(_buffer, allowMalformed: true).trimRight());
        }
        reset();
      } else if (_buffer.length == 256) {
        _overflow = true;
      } else if (!_overflow) {
        _buffer.add(byte);
      }
    }
    return lines;
  }

  void reset() {
    _buffer.clear();
    _overflow = false;
  }
}
