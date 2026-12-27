import 'package:esp32_toy/phrase_resolver.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('verifier hash uses the raw 32 bytes', () {
    expect(
      PairingRepository.verifierHash(List.generate(32, (i) => i)),
      '630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd',
    );
  });

  test('accepts physical board and compatibility proof formats', () {
    final proof = 'ab' * 32;
    expect(PairingRepository.parseProof('CLOUD PROOF $proof'), proof);
    expect(PairingRepository.parseProof('BLE PROOF $proof'), proof);
    expect(PairingRepository.parseProof('CLOUD WAIT BUTTON'), isNull);
    expect(
      PairingRepository.parseProof('CLOUD PROOF ${proof.toUpperCase()}'),
      isNull,
    );
    expect(PairingRepository.parseProof('CLOUD PROOF $proof 00'), isNull);
  });
}
