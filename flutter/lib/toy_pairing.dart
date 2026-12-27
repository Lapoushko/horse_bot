part of 'phrase_resolver.dart';

enum PairingState {
  searching('Поиск игрушки…'),
  connecting('Подключение по Bluetooth…'),
  readingDeviceId('Получаю идентификатор игрушки…'),
  waitingButton('Нажмите кнопку на игрушке для подтверждения привязки'),
  verifying('Проверяю подтверждение…'),
  paired('Игрушка привязана к серверу.'),
  timeout('Кнопка не нажата вовремя или срок привязки истёк.'),
  error('Не удалось привязать игрушку.');

  const PairingState(this.label);
  final String label;
}

class PairingSession {
  const PairingSession(
    this.deviceId,
    this.challenge,
    this.nonce,
    this.lifetime,
  );
  final String deviceId;
  final String challenge;
  final String nonce;
  final Duration lifetime;
}

typedef ToyBleExchange =
    Future<String> Function(String, bool Function(String), Duration);

class PairingRepository {
  static String verifierHash(List<int> bytes) =>
      sha256.convert(bytes).toString();

  static String? parseProof(String line) => RegExp(
    r'^(?:CLOUD|BLE) PROOF ([0-9a-f]{64})$',
  ).firstMatch(line)?.group(1);

  Future<CloudSession> pair(
    Uri endpoint,
    ToyBleExchange exchange,
    void Function(PairingState) report,
    bool Function() connected,
  ) async {
    void checkConnection() {
      if (!connected()) throw const FormatException('Bluetooth отключился.');
    }

    report(PairingState.readingDeviceId);
    final id = await exchange(
      'CLOUD ID',
      (s) => s.startsWith('CLOUD ID '),
      const Duration(seconds: 5),
    );
    const device = 'esp32-demo-01';
    if (id != 'CLOUD ID $device') {
      throw const FormatException('Неизвестный идентификатор игрушки.');
    }
    checkConnection();
    final random = Random.secure();
    final bytes = List.generate(32, (_) => random.nextInt(256));
    final verifier =
        bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final challengeClock = Stopwatch()..start();
    final (status, data) = await ToyApiClient._post(
      endpoint.replace(path: '/v1/pairing/start'),
      {'device_id': device, 'verifier_hash': verifierHash(bytes)},
    );
    if (status != 200 ||
        data is! Map ||
        data['challenge'] is! String ||
        data['nonce'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(data['nonce'] as String)) {
      throw const FormatException('Сервер не выдал вызов привязки.');
    }
    final ttl = data['expires_in'];
    final pairing = PairingSession(
      device,
      data['challenge'] as String,
      data['nonce'] as String,
      Duration(seconds: ttl is int && ttl > 0 && ttl <= 120 ? ttl : 120),
    );
    final remaining = pairing.lifetime - challengeClock.elapsed;
    if (remaining <= Duration.zero) throw TimeoutException('pairing');
    checkConnection();
    final nonce = pairing.nonce;
    final proofLine = await exchange('CLOUD NONCE $nonce', (line) {
      if (line == 'CLOUD WAIT BUTTON' && connected()) {
        report(PairingState.waitingButton);
      }
      return parseProof(line) != null || line.startsWith('CLOUD ERR ');
    }, remaining);
    checkConnection();
    final proof = parseProof(proofLine);
    if (proof == null) {
      throw const FormatException('Плата отклонила запрос привязки.');
    }
    report(PairingState.verifying);
    final (
      finished,
      reply,
    ) = await ToyApiClient._post(endpoint.replace(path: '/v1/pairing/finish'), {
      'device_id': pairing.deviceId,
      'challenge': pairing.challenge,
      'verifier': verifier,
      'proof': proof,
    });
    checkConnection();
    if (finished == 401 || finished == 403) {
      throw const FormatException(
        'Подтверждение игрушки отклонено или срок привязки истёк.',
      );
    }
    if (finished != 200 || reply is! Map || reply['refresh_token'] is! String) {
      throw const FormatException('Сервер не завершил привязку.');
    }
    final session = ToyApiClient._sessionFromReply(endpoint, reply);
    final tokens = AuthTokens(verifier, reply['refresh_token'] as String);
    await TokenRepository().save(endpoint, tokens);
    return session.._deviceTokens = tokens;
  }
}
