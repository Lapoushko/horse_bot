import 'dart:math';
import 'dart:typed_data';

class BoardRecording {
  const BoardRecording._(this.pcm, this.peak, this.rms);

  factory BoardRecording.analyze(Uint8List pcm) {
    if (pcm.isEmpty || pcm.length.isOdd) {
      throw const FormatException('Некорректная запись PCM16.');
    }
    final bytes = ByteData.sublistView(pcm);
    final samples = pcm.length ~/ 2;
    var sum = 0;
    var squares = 0;
    var peak = 0;
    for (var index = 0; index < pcm.length; index += 2) {
      final sample = bytes.getInt16(index, Endian.little);
      peak = max(peak, sample.abs());
      sum += sample;
      squares += sample * sample;
    }
    final mean = sum / samples;
    final rms = sqrt(max(0, squares / samples - mean * mean));
    return BoardRecording._(pcm, peak, rms);
  }

  final Uint8List pcm;
  final int peak;
  final double rms;

  double get seconds => pcm.length / 32000;
  bool get isFlat => rms == 0;
  double get dbfs => 20 * log(rms / 32768) / ln10;

  Uint8List toWav() {
    final wav = Uint8List(44 + pcm.length);
    wav.setAll(0, 'RIFF'.codeUnits);
    wav.setAll(8, 'WAVEfmt '.codeUnits);
    wav.setAll(36, 'data'.codeUnits);
    final header = ByteData.sublistView(wav);
    header
      ..setUint32(4, wav.length - 8, Endian.little)
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little)
      ..setUint16(22, 1, Endian.little)
      ..setUint32(24, 16000, Endian.little)
      ..setUint32(28, 32000, Endian.little)
      ..setUint16(32, 2, Endian.little)
      ..setUint16(34, 16, Endian.little)
      ..setUint32(40, pcm.length, Endian.little);
    wav.setAll(44, pcm);
    return wav;
  }
}
