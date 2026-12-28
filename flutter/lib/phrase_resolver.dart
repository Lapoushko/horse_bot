import 'dart:async';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'dart:convert';
import 'dart:io';

import 'package:commands_api/commands_api.dart';
import 'package:flutter/foundation.dart';

part 'toy_pairing.dart';
part 'token_repository.dart';
part 'toy_api_client.dart';

const _units = [
  'ноль',
  'один',
  'два',
  'три',
  'четыре',
  'пять',
  'шесть',
  'семь',
  'восемь',
  'девять',
  'десять',
  'одиннадцать',
  'двенадцать',
  'тринадцать',
  'четырнадцать',
  'пятнадцать',
  'шестнадцать',
  'семнадцать',
  'восемнадцать',
  'девятнадцать',
];
const _tens = [
  '',
  '',
  'двадцать',
  'тридцать',
  'сорок',
  'пятьдесят',
  'шестьдесят',
  'семьдесят',
  'восемьдесят',
  'девяносто',
];
const _hundreds = [
  '',
  'сто',
  'двести',
  'триста',
  'четыреста',
  'пятьсот',
  'шестьсот',
  'семьсот',
  'восемьсот',
  'девятьсот',
];

final _numbers = {
  for (var n = 0; n < 1000; n++) _spell(n): '$n',
  for (var n = 21; n < 1000; n++)
    if (n % 10 == 1 && n % 100 != 11)
      _spell(n).replaceFirst(RegExp(r'один$'), 'одна'): '$n',
  for (var n = 22; n < 1000; n++)
    if (n % 10 == 2 && n % 100 != 12)
      _spell(n).replaceFirst(RegExp(r'два$'), 'две'): '$n',
  'одна': '1',
  'одно': '1',
  'две': '2',
  'нуль': '0',
};

String _spell(int n) {
  final rest = n % 100;
  return [
    if (n >= 100) _hundreds[n ~/ 100],
    if (rest < 20 && (rest != 0 || n == 0)) _units[rest],
    if (rest >= 20) _tens[rest ~/ 10],
    if (rest >= 20 && rest % 10 != 0) _units[rest % 10],
  ].join(' ');
}

String comparablePhrase(String phrase) {
  final words = normalizePhrase(phrase).split(' ');
  final result = <String>[];
  for (var i = 0; i < words.length;) {
    var matched = false;
    for (var size = 3; size > 0; size--) {
      if (i + size > words.length) continue;
      final number = _numbers[words.skip(i).take(size).join(' ')];
      if (number == null) continue;
      result.add(number);
      i += size;
      matched = true;
      break;
    }
    if (!matched) result.add(words[i++]);
  }
  return result.join(' ');
}

class CloudPhraseReply {
  const CloudPhraseReply({
    this.message,
    this.plan,
    this.transcript,
    this.voiceWav,
    this.speechAfter,
    this.voiceSteps,
    this.spokenText,
  });

  final List<List<String>>? voiceSteps;
  final int? speechAfter;
  final String? spokenText;
  final List<int>? voiceWav;

  final String? transcript;

  final String? message;
  final ToyCommand? plan;
}

typedef PhraseRequest =
    Future<CloudPhraseReply> Function(
      String profile,
      String phrase, {
      Uri? endpoint,
      CloudSession? session,
      bool dialogue,
    });

typedef CloudLogin =
    Future<CloudSession> Function(
      Uri endpoint,
      String username,
      String password,
    );

class CloudLoginRequired implements Exception {
  const CloudLoginRequired();
}

class CloudSession {
  CloudSession({
    required this.origin,
    required String token,
    required this.expiresAt,
    required Set<String> profiles,
  }) : _token = token,
       profiles = Set.unmodifiable(profiles);

  String? _user;
  String? get siteOwner {
    final identity = _user ?? _deviceTokens?.verifier;
    return identity == null
        ? null
        : sha256.convert(utf8.encode('$origin|$identity')).toString();
  }

  final String origin;
  String _token;
  DateTime expiresAt;
  AuthTokens? _deviceTokens;
  Future<void>? _refreshing;
  final Set<String> profiles;

  bool isActiveFor(Uri endpoint) =>
      CloudPhraseResolver.supportsLogin(endpoint) &&
      endpoint.origin == origin &&
      (_deviceTokens != null || DateTime.now().isBefore(expiresAt));
}

class CloudPhraseResolver {
  static const _resolvePath = '/v1/commands/resolve';
  static const _usbServer = 'http://127.0.0.1:8766';
  static const _gateway = 'https://toy.example.invalid';

  static bool supportsLogin(Uri address) =>
      address.scheme == 'https' && address.path == _resolvePath;

  static Uri? parseServerAddress(String value) {
    final text = value.trim();
    if (text.isEmpty || RegExp(r'\s').hasMatch(text)) return null;
    final uri = Uri.tryParse(text);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    return uri.path.isEmpty || uri.path == '/'
        ? uri.replace(path: _resolvePath)
        : uri;
  }

  static Uri? get defaultEndpoint {
    const publishedUrl = String.fromEnvironment(
      'TOY_COMMAND_API',
      defaultValue: _gateway,
    );
    if (kDebugMode && Platform.isAndroid && publishedUrl == _usbServer) {
      return Uri.parse('$_usbServer$_resolvePath');
    }
    return parseServerAddress(publishedUrl);
  }

  static Future<CloudSession> signIn(
    Uri endpoint,
    String username,
    String password,
  ) async {
    if (!supportsLogin(endpoint)) {
      throw const FormatException(
        'Для входа нужен HTTPS-адрес мобильного API.',
      );
    }
    final (status, data) = await ToyApiClient._post(
      endpoint.replace(path: '/v1/auth/login'),
      {'username': username, 'password': password},
    );
    if (status == HttpStatus.unauthorized) {
      throw const FormatException('Проверь логин и пароль.');
    }
    if (status != HttpStatus.ok) {
      throw const FormatException('Не удалось войти. Попробуй ещё раз.');
    }
    if (data is! Map<String, dynamic>) {
      throw const FormatException('Некорректный ответ при входе.');
    }
    final token = data['access_token'];
    final ttl = data['expires_in'];
    final profiles = data['profiles'];
    if (token is! String ||
        token.isEmpty ||
        token.length > 2048 ||
        RegExp(r'[^A-Za-z0-9_.-]').hasMatch(token) ||
        ttl is! int ||
        ttl <= 0 ||
        ttl > 31536000 ||
        profiles is! List ||
        profiles.any((profile) => profile is! String || profile.isEmpty)) {
      throw const FormatException('Некорректный ответ при входе.');
    }
    return CloudSession(
      origin: endpoint.origin,
      token: token,
      expiresAt: DateTime.now().add(Duration(seconds: ttl)),
      profiles: profiles.cast<String>().toSet(),
    ).._user = username;
  }

  static Future<CloudPhraseReply> resolve(
    String profile,
    String phrase, {
    Uri? endpoint,
    CloudSession? session,
    bool dialogue = false,
  }) async {
    final address = endpoint ?? defaultEndpoint;
    if (address == null) {
      throw const FormatException('Укажи HTTPS-адрес сервера.');
    }
    final activeSession =
        session?.isActiveFor(address) == true ? session : null;
    if (activeSession != null && !activeSession.profiles.contains(profile)) {
      throw const FormatException(
        'У аккаунта нет доступа к этому профилю. Выбери доступный профиль.',
      );
    }
    final sendDialogue = dialogue && activeSession != null;
    final (status, data) = await ToyApiClient.post(
      sendDialogue ? address.replace(path: '/v1/dialogue') : address,
      {'profile_id': profile, 'text': phrase, if (sendDialogue) 'history': []},
      session: activeSession,
      maxResponseBytes: 1340000,
    );
    switch (status) {
      case HttpStatus.ok:
        return decodeReply(data, phrase);
      case HttpStatus.unauthorized:
        if (supportsLogin(address)) throw const CloudLoginRequired();
        throw const FormatException('Сервер отклонил запрос. Проверь доступ.');
      case HttpStatus.forbidden:
        throw const FormatException('У аккаунта нет доступа к этому профилю.');
      case HttpStatus.notFound:
        throw const FormatException(
          'Маршрут не найден. Проверь адрес сервера.',
        );
      case HttpStatus.tooManyRequests:
        throw const FormatException('Сервер занят. Попробуй ещё раз.');
      default:
        throw const FormatException('Сервер не обработал фразу.');
    }
  }

  static Future<CloudPhraseReply> recognizeRecording(
    String profile,
    List<int> pcm,
    Uri endpoint,
    CloudSession? session, {
    bool Function(String)? matchesSite,
    void Function(String)? mark,
    void Function(String, String)? metric,
  }) async {
    if (session == null || !session.isActiveFor(endpoint)) {
      throw const CloudLoginRequired();
    }
    if (!session.profiles.contains(profile)) {
      throw const FormatException('У аккаунта нет доступа к этому профилю.');
    }
    final audio = base64Encode(pcm);
    String? transcript;
    if (matchesSite != null) {
      final (code, body) = await ToyApiClient.post(
        endpoint.replace(path: '/v1/site/transcribe'),
        {'profile_id': profile, 'audio': audio},
        session: session,
        maxResponseBytes: 16384,
      );
      if (code == 401) throw const CloudLoginRequired();
      if (code == 200 && body is Map && body['text'] is String) {
        transcript = body['text'] as String;
        if (transcript.trim().isEmpty) {
          throw const FormatException('Речь не распознана.');
        }
        mark?.call('Речь распознана');
        if (matchesSite(transcript)) {
          return CloudPhraseReply(transcript: transcript);
        }
      } else if (![403, 404, 405, 501].contains(code)) {
        throw const FormatException('Не удалось распознать запись.');
      }
    }
    final (status, data) = await ToyApiClient.post(
      endpoint.replace(path: '/v1/dialogue'),
      {
        'profile_id': profile,
        if (transcript == null) 'audio': audio else 'text': transcript,
        'history': [],
      },
      mark: mark,
      session: session,
      maxResponseBytes: 1340000,
    );
    if (status == HttpStatus.unauthorized) throw const CloudLoginRequired();
    if (status != HttpStatus.ok || data is! Map<String, dynamic>) {
      throw const FormatException('Сервер не обработал запись с ESP32.');
    }
    mark?.call('Ответ сервера с распознаванием');
    final timings = data['timings'];
    for (final name in ['stt_ms', 'llm_ms', 'tts_ms']) {
      final value = timings is Map ? timings[name] : data[name];
      if (value is num) metric?.call(name, '$value мс');
    }
    final text = transcript ?? data['text'];
    if (text is! String || text.trim().isEmpty) {
      return const CloudPhraseReply(
        message:
            'Сервер не вернул распознанный текст. Проверь звук кнопкой «Прослушать запись».',
      );
    }
    if (matchesSite?.call(text) == true) {
      return CloudPhraseReply(transcript: text);
    }
    final reply = decodeReply(data, text);
    return CloudPhraseReply(
      message: reply.message,
      plan: reply.plan,
      transcript: text,
      voiceWav: reply.voiceWav,
      speechAfter: reply.speechAfter,
      voiceSteps: reply.voiceSteps,
      spokenText: reply.spokenText,
    );
  }

  static CloudPhraseReply decodeReply(Object? data, String phrase) {
    if (data is! Map<String, dynamic>) {
      throw const FormatException('Некорректный ответ сервера.');
    }
    final wav = switch (data['audio_wav']) {
      final String wav when wav.length <= 1280060 => base64Decode(wav),
      null => null,
      _ =>
        throw const FormatException(
          'Сервер вернул некорректный голосовой ответ.',
        ),
    };
    final value = data['say'];
    final message =
        value is String && value.trim().isNotEmpty ? value.trim() : null;
    switch (data['status']) {
      case 'chat':
        if (message == null && wav == null) {
          throw const FormatException('Сервер вернул пустой ответ.');
        }
        return CloudPhraseReply(
          message: message,
          spokenText: message,
          voiceWav: wav,
        );
      case 'command_unknown':
        return CloudPhraseReply(
          spokenText: message,
          voiceWav: wav,
          message: message ?? 'Сервер не нашёл команду.',
        );
      case 'ignored':
        return CloudPhraseReply(message: message ?? 'Сервер пропустил фразу.');
      case 'execute':
        final steps = data['steps'];
        int? after;
        final moves = <List<String>>[];
        final all = <List<String>>[];
        int count = 0;
        if (steps is List) {
          if (steps.length > 16) {
            throw const FormatException('Максимум 16 шагов.');
          }
          for (final raw in steps) {
            if (raw is! List ||
                raw.isEmpty ||
                raw.toSet().length != raw.length ||
                !raw.every(
                  (a) => const {'blink', 'dance', 'say'}.contains(a),
                )) {
              throw const FormatException('Недопустимый шаг команды.');
            }
            final step = raw.cast<String>();
            all.add(step);
            if (step.contains('say')) {
              if (++count > 4 || (message == null && wav == null)) {
                throw const FormatException(
                  'Нужен звук для реплики. Максимум 4 реплики.',
                );
              }
              after ??= moves.length;
            }
            final move = step.where((a) => a != 'say').toList();
            if (move.isNotEmpty) {
              moves.add(move);
            }
          }
        }
        return CloudPhraseReply(
          voiceSteps: after == null ? null : all,
          message: message,
          spokenText: message,
          voiceWav: wav,
          speechAfter: after,
          plan:
              after == null
                  ? decodePlan(data, phrase)
                  : moves.isEmpty
                  ? null
                  : decodePlan({...data, 'steps': moves}, phrase),
        );
      default:
        throw const FormatException('Сервер вернул неподдерживаемый ответ.');
    }
  }

  static ToyCommand? decodePlan(Object? data, String phrase) {
    if (data is! Map<String, dynamic>) {
      throw const FormatException('Некорректный ответ сервера.');
    }
    if (const {'command_unknown', 'ignored'}.contains(data['status'])) {
      return null;
    }
    final steps = data['steps'];
    if (data['status'] != 'execute' || (steps is List && steps.length > 16)) {
      throw const FormatException('Сервер вернул неподдерживаемый план.');
    }
    try {
      return ToyCommand.fromJson({
        ...data,
        'phrase':
            ToyCommand.isValidPhrase(phrase) ? phrase : 'Команда с сервера',
      });
    } on FormatException {
      throw const FormatException('Сервер вернул неподдерживаемый план.');
    }
  }
}
