part of 'phrase_resolver.dart';

class AuthTokens {
  const AuthTokens(this.verifier, this.refreshToken);
  final String verifier;
  final String refreshToken;
}

class TokenRepository {
  static const _storage = MethodChannel('esp32toy/owner_keys');
  Map<String, String> _key(Uri endpoint) => {
    'id': 'toy-cloud@${endpoint.origin}',
  };

  Future<void> save(Uri endpoint, AuthTokens tokens) =>
      _storage.invokeMethod<void>('write', {
        ..._key(endpoint),
        'key': jsonEncode([tokens.verifier, tokens.refreshToken]),
      });

  Future<void> clear(Uri endpoint) =>
      _storage.invokeMethod<void>('delete', _key(endpoint));

  Future<CloudSession?> restore(Uri endpoint) async {
    final stored = await _storage.invokeMethod<String>('read', _key(endpoint));
    if (stored == null) return null;
    final value = jsonDecode(stored);
    if (value is! List || value.length != 2 || value.any((e) => e is! String)) {
      return null;
    }
    final session = CloudSession(
      origin: endpoint.origin,
      token: '',
      expiresAt: DateTime.fromMillisecondsSinceEpoch(0),
      profiles: {'demo-light'},
    ).._deviceTokens = AuthTokens(value[0] as String, value[1] as String);
    await ToyApiClient.refresh(endpoint, session);
    return session;
  }
}
