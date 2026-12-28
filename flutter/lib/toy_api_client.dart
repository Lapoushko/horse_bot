part of 'phrase_resolver.dart';

class ToyApiClient {
  static Future<(int, Object?)> post(
    Uri uri,
    Map<String, Object> body, {
    CloudSession? session,
    String method = "POST",
    void Function(String)? mark,
    Uri? authGateway,
    Map<String, String> deviceHeaders = const {},
    required int maxResponseBytes,
  }) async {
    if (session?._deviceTokens != null &&
        DateTime.now()
            .add(const Duration(minutes: 1))
            .isAfter(session!.expiresAt)) {
      await refresh(authGateway ?? uri, session);
    }
    Future<(int, Object?)> send() => _post(
      uri,
      body,
      mark: mark,
      deviceHeaders: deviceHeaders,
      sessionToken: session?._token,
      method: method,
      maxResponseBytes: maxResponseBytes,
    );
    final first = await send();
    final oldHistorySession =
        method == 'DELETE' &&
        uri.path == '/v1/dialogue/history' &&
        first.$1 == 409;
    if ((first.$1 != 401 && !oldHistorySession) ||
        session?._deviceTokens == null) {
      return first;
    }
    await refresh(authGateway ?? uri, session!);
    final second = await send();
    if (second.$1 == 401) await _invalidate(authGateway ?? uri, session);
    return second;
  }

  static Future<Never> _invalidate(Uri endpoint, CloudSession session) async {
    session._deviceTokens = null;
    session.expiresAt = DateTime.fromMillisecondsSinceEpoch(0);
    await TokenRepository().clear(endpoint);
    throw const FormatException(
      'Срок привязки истёк или сеанс отклонён. Привяжи игрушку заново.',
    );
  }

  static Future<void> refresh(Uri endpoint, CloudSession session) async {
    final pending = session._refreshing;
    if (pending != null) return pending;
    final operation = _refresh(endpoint, session);
    session._refreshing = operation;
    try {
      await operation;
    } finally {
      session._refreshing = null;
    }
  }

  static Future<void> _refresh(Uri endpoint, CloudSession session) async {
    final tokens = session._deviceTokens!;
    final (status, data) = await _post(
      endpoint.replace(path: '/v1/auth/refresh'),
      {'refresh_token': tokens.refreshToken, 'verifier': tokens.verifier},
    );
    if (status == 401 || status == 403) await _invalidate(endpoint, session);
    if (status != 200) throw const FormatException('Сервер не обновил сеанс.');
    final fresh = _sessionFromReply(endpoint, data);
    final rotated = data is Map ? data['refresh_token'] : null;
    if (rotated is String && rotated.isNotEmpty) {
      final keys = AuthTokens(tokens.verifier, rotated);
      await TokenRepository().save(endpoint, keys);
      session._deviceTokens = keys;
    }
    session._token = fresh._token;
    session.expiresAt = fresh.expiresAt;
  }

  static CloudSession _sessionFromReply(Uri endpoint, Object? data) {
    if (data is! Map ||
        data['access_token'] is! String ||
        !RegExp(
          r'^[A-Za-z0-9_.-]{1,2048}$',
        ).hasMatch(data['access_token'] as String) ||
        data['expires_in'] is! int ||
        (data['expires_in'] as int) <= 0 ||
        (data['expires_in'] as int) > 31536000 ||
        data['profiles'] is! List ||
        !(data['profiles'] as List).every((e) => e is String)) {
      throw const FormatException('Сервер вернул некорректный сеанс.');
    }
    return CloudSession(
      origin: endpoint.origin,
      token: data['access_token'] as String,
      expiresAt: DateTime.now().add(
        Duration(seconds: data['expires_in'] as int),
      ),
      profiles: (data['profiles'] as List).cast<String>().toSet(),
    );
  }

  static Future<(int, Object?)> _post(
    Uri address,
    Map<String, Object> payload, {
    void Function(String)? mark,
    Map<String, String> deviceHeaders = const {},
    String? sessionToken,
    String method = "POST",
    int maxResponseBytes = 64 * 1024,
  }) async {
    final client =
        HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final request =
          await (method == 'POST'
              ? client.postUrl(address)
              : client.openUrl(method, address));
      request.followRedirects = false;
      for (final name in ['X-Device-Id', 'X-Device-Key']) {
        if (deviceHeaders[name] != null) {
          request.headers.set(name, deviceHeaders[name]!);
        }
      }
      request.headers.contentType = ContentType.json;
      if (sessionToken != null) {
        request.headers.set('X-Toy-Session', sessionToken);
        request.headers.set('Authorization', 'Bearer $sessionToken');
      }
      if (method != "GET" && method != "DELETE") {
        request.add(utf8.encode(jsonEncode(payload)));
      }
      if (mark != null) {
        await request.flush().timeout(const Duration(seconds: 10));
        mark('Тело HTTP передано');
      }
      final response = await request.close().timeout(
        const Duration(seconds: 35),
      );
      if (response.statusCode != HttpStatus.ok) {
        return (response.statusCode, null);
      }

      final body = await response
          .fold(<int>[], (bytes, chunk) {
            if (bytes.length + chunk.length > maxResponseBytes) {
              throw const FormatException('Ответ сервера слишком большой.');
            }
            return bytes..addAll(chunk);
          })
          .timeout(const Duration(seconds: 10));
      final Object? data;
      try {
        data = jsonDecode(utf8.decode(body));
      } on FormatException {
        throw const FormatException('Некорректный ответ сервера.');
      }
      return (response.statusCode, data);
    } on TimeoutException {
      throw const FormatException(
        'Сервер не ответил вовремя. Попробуй ещё раз.',
      );
    } on SocketException {
      throw FormatException(
        address.scheme == 'http'
            ? 'Тестовый сервер на ПК недоступен. Проверь USB и adb reverse.'
            : 'Сервер недоступен. Проверь адрес и интернет.',
      );
    } on HandshakeException {
      throw const FormatException(
        'Не удалось установить защищённое соединение с сервером.',
      );
    } finally {
      client.close(force: true);
    }
  }
}
