import 'dart:typed_data';

enum MicState { idle, recording, ready, full, error }

class ToyEvent {
  const ToyEvent(this.state, this.recordId, this.sampleRate, this.samples);
  final MicState state;
  final int recordId;
  final int sampleRate;
  final int samples;
  bool get complete => state == MicState.ready || state == MicState.full;
  int get byteCount => samples * 2;

  static final _pattern = RegExp(
    r'^MIC (idle|recording|ready|full|error) id=(\d+) armed=[01] rate=(\d+) samples=(\d+) capacity=\d+$',
  );

  static ToyEvent? parse(String line) {
    final match = _pattern.firstMatch(line);
    if (match == null) return null;
    return ToyEvent(
      MicState.values.byName(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
      int.parse(match[4]!),
    );
  }
}

class MicRecording {
  const MicRecording(this.recordId, this.generation, this.pcm);
  final int recordId;
  final int generation;
  final Uint8List pcm;
}
