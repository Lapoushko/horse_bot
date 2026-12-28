import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:connection_impl/connection_impl.dart';
import 'package:flutter/services.dart';

import 'package:esp32_toy/phrase_resolver.dart';
import 'package:esp32_toy/site_commands.dart';
import 'package:esp32_toy/site_api.dart';
import 'package:flutter_test/flutter_test.dart';

// Map the HTTPS requests to a loopback fixture after recording their URI.
class _LoopbackClient implements HttpClient {
  _LoopbackClient(this.client, this.port, this.addresses);

  final HttpClient client;
  final int port;
  final List<Uri> addresses;

  @override
  set connectionTimeout(Duration? value) => client.connectionTimeout = value;

  @override
  set findProxy(String Function(Uri)? value) => client.findProxy = value;

  @override
  Future<HttpClientRequest> postUrl(Uri url) {
    addresses.add(url);
    return client.postUrl(Uri.http('127.0.0.1:$port', url.path));
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    addresses.add(url);
    return client.openUrl(
      method,
      Uri.http('127.0.0.1:$port', url.path, url.queryParameters),
    );
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    addresses.add(url);
    return client.getUrl(Uri.http('127.0.0.1:$port', url.path));
  }

  @override
  Future<HttpClientRequest> putUrl(Uri url) {
    addresses.add(url);
    return client.putUrl(Uri.http('127.0.0.1:$port', url.path));
  }

  @override
  void close({bool force = false}) => client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // These unit tests have real loopback servers.
  HttpOverrides.global = null;
  test(
    'SITE REST controller headers, polling, cancellation and transcript before dialogue',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final outside = Zone.current;
      final addresses = <Uri>[];
      final storage = <String, String>{};
      const keys = MethodChannel('esp32toy/owner_keys');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(keys, (call) async {
        final id = call.arguments['id'] as String;
        if (call.method == 'write') {
          storage[id] = call.arguments['key'];
          return null;
        }
        return storage[id];
      });
      addTearDown(() => messenger.setMockMethodCallHandler(keys, null));
      final op = 'a' * 32;
      final binding = (device: 'phone', site: 'map', route: SiteRoute.cloud);
      final job = SiteJob(
        op,
        binding,
        DateTime.now().millisecondsSinceEpoch ~/ 1000 + 15,
      );
      final methods = <String>[];
      server.listen((request) async {
        final body = await utf8.decoder.bind(request).join();
        final path = request.uri.path;
        methods.add('${request.method} $path');
        Object data;
        if (path == '/v1/auth/login') {
          data = {
            'access_token': 'test.session',
            'expires_in': 3600,
            'profiles': ['demo-light'],
          };
        } else if (path == '/v1/site/transcribe') {
          data = {'text': 'открой карту'};
        } else if (path == '/v1/devices') {
          data = {'deviceId': 'phone', 'deviceKey': 'fixture'};
        } else {
          expect(path, '/v1/jobs');
          expect(request.headers.value('X-Device-Id'), 'phone');
          expect(request.headers.value('X-Device-Key'), 'fixture');
          expect(request.headers.value('Authorization'), 'Bearer test.session');
          if (request.method == 'POST') {
            expect(jsonDecode(body), job.envelope());
          } else {
            expect(request.uri.queryParameters, {
              'op': op,
              'deviceId': 'phone',
            });
          }
          data = {
            'op': op,
            'deviceId': 'phone',
            'siteId': 'map',
            'outcome': request.method == 'POST' ? null : 'OK',
          };
        }
        request.response.write(jsonEncode(data));
        await request.response.close();
      });
      await HttpOverrides.runZoned(
        () async {
          final gateway = CloudPhraseResolver.defaultEndpoint!;
          final user = await CloudPhraseResolver.signIn(
            gateway,
            'owner',
            'example',
          );
          final reply = await CloudPhraseResolver.recognizeRecording(
            'demo-light',
            [0, 0],
            gateway,
            user,
            matchesSite: (s) => s == 'открой карту',
          );
          expect(reply.transcript, 'открой карту');
          final api = SiteRestApi(gateway, Uri.https('sites.example.invalid'));
          await api.register(
            user,
            const ExecutorDevice('phone', 'Phone', 'Android', true, {
              ActionKind.openSite,
            }),
          );
          expect(await api.submit(user, job, () => true), SiteResult.ok);
          await api.cancel(user, job);
        },
        createHttpClient:
            (ctx) => _LoopbackClient(
              outside.run(() => HttpClient(context: ctx)),
              server.port,
              addresses,
            ),
      );
      expect(methods, [
        'POST /v1/auth/login',
        'POST /v1/site/transcribe',
        'POST /v1/devices',
        'POST /v1/jobs',
        'GET /v1/jobs',
        'DELETE /v1/jobs',
      ]);
    },
  );

  test('receives board audio and returns a strict WAV to the speaker', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final wav = Uint8List(48);
    final header = ByteData.sublistView(wav);
    wav.setAll(0, 'RIFF'.codeUnits);
    wav.setAll(8, 'WAVEfmt '.codeUnits);
    wav.setAll(36, 'data'.codeUnits);
    header
      ..setUint32(4, 40, Endian.little)
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little)
      ..setUint16(22, 1, Endian.little)
      ..setUint32(24, 16000, Endian.little)
      ..setUint32(28, 32000, Endian.little)
      ..setUint16(32, 2, Endian.little)
      ..setUint16(34, 16, Endian.little)
      ..setUint32(40, 4, Endian.little);
    const pcm = [1, 0, 2, 0];
    wav.setAll(44, pcm);
    final addresses = <Uri>[];
    final uploads = <Object?>[];
    const ticket = '/mic/0123456789abcdef0123456789abcdef';
    const voiceTicket = '/voice/0123456789abcdef0123456789abcdef';
    late final BleMicrophone mic;
    var played = 0;
    server.listen((request) async {
      if (request.uri.path == ticket) {
        request.response.contentLength = wav.length;
        request.response.add(wav);
      } else if (request.uri.path == voiceTicket) {
        expect(request.method, 'PUT');
        expect(request.contentLength, wav.length);
        expect(request.headers.contentType?.mimeType, 'audio/wav');
        expect(request.headers.value('transfer-encoding'), isNull);
        expect(request.headers.value('expect'), isNull);
        expect(await request.expand((bytes) => bytes).toList(), wav);
        played++;
        mic.receive('AUDIO PLAYING');
        mic.receive('AUDIO DONE');
        request.response.statusCode = HttpStatus.accepted;
      } else {
        uploads.add(request.headers.value('X-Toy-Session'));
        uploads.add(jsonDecode(await utf8.decoder.bind(request).join()));
        request.response.write(
          jsonEncode({
            'status': 'chat',
            'text': 'Привет',
            'say': 'Привет с сервера!',
            'audio_wav': base64Encode(wav),
          }),
        );
      }
      await request.response.close();
    });

    const keys = MethodChannel('esp32toy/owner_keys');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final key = List.filled(64, 'a').join();
    messenger.setMockMethodCallHandler(keys, (call) async => key);
    addTearDown(() => messenger.setMockMethodCallHandler(keys, null));
    var statusId = 10;
    final commands = <String>[];
    mic = BleMicrophone('device-id', (command) async {
      commands.add(command);
      mic.receive(switch (command) {
        'PAIR STATUS' => 'PAIR LINKED',
        'AUTH' => 'AUTH READY',
        _ when command == 'AUTH KEY $key' => 'AUTH OK',
        'AUDIO DIALOG' => 'AUDIO idle volume=100 mode=dialog',
        'MIC STATUS' =>
          'MIC ready id=$statusId armed=1 rate=16000 samples=2 capacity=16000',
        'AUDIO STATUS' => 'AUDIO waiting volume=100 mode=dialog',
        'AUDIO PUT' => 'AUDIO URL http://192.168.1.7:8081$voiceTicket',
        'CAPS' => 'ERR command',
        'MIC ARM' =>
          'MIC idle id=0 armed=1 rate=16000 samples=0 capacity=16000',
        'MIC FILE 9' => 'MIC FILE 9 48 http://192.168.1.7:8080$ticket',
        _ => 'MIC ERR invalid_or_busy',
      });
      return true;
    });
    addTearDown(mic.dispose);
    final outside = Zone.current;
    final endpoint = Uri.https('gateway.test', '/v1/commands/resolve');
    await HttpOverrides.runZoned(
      () async {
        await mic.enable(allowPairing: false);
        final recording = mic.recordings.first;
        mic.receive(
          'MIC ready id=9 armed=1 rate=16000 samples=2 capacity=16000',
        );
        final received = await recording.timeout(const Duration(seconds: 5));
        expect(received, pcm);
        final session = CloudSession(
          origin: endpoint.origin,
          token: 'test.session',
          expiresAt: DateTime.now().add(const Duration(minutes: 1)),
          profiles: {'demo-light'},
        );
        final reply = await CloudPhraseResolver.recognizeRecording(
          'demo-light',
          received,
          endpoint,
          session,
        );
        expect(reply.transcript, 'Привет');
        expect(reply.message, 'Привет с сервера!');
        final generation = mic.replyGeneration;
        await mic.playVoice(wav, generation: generation);
        expect(played, 0);
        statusId = 9;
        await mic.playVoice(
          Uint8List.fromList(reply.voiceWav!),
          generation: generation,
        );
        expect(mic.voiceStatus, 'ESP32 завершила воспроизведение.');
        await mic.playVoice(wav, generation: generation);
        expect(played, 1);
      },
      createHttpClient:
          (context) => _LoopbackClient(
            outside.run(() => HttpClient(context: context)),
            server.port,
            addresses,
          ),
    );
    expect(commands, [
      'PAIR STATUS',
      'AUTH',
      'AUTH KEY $key',
      'CAPS',
      'MIC ARM',
      'AUDIO DIALOG',
      'MIC FILE 9',
      'MIC STATUS',
      'MIC STATUS',
      'AUDIO STATUS',
      'AUDIO PUT',
    ]);
    expect(addresses, [
      Uri.parse('http://192.168.1.7:8080$ticket'),
      endpoint.replace(path: '/v1/dialogue'),
      Uri.parse('http://192.168.1.7:8081$voiceTicket'),
    ]);
    expect(uploads, [
      'test.session',
      {'profile_id': 'demo-light', 'audio': base64Encode(pcm), 'history': []},
    ]);
    expect(
      () => BleMicrophone.wavAddress('http://8.8.8.8:8080$ticket'),
      throwsFormatException,
    );
    expect(
      () => BleMicrophone.pcmFromWav(Uint8List(48), 4),
      throwsFormatException,
    );
  });

  test('matches spoken numbers to numeric commands', () {
    expect(comparablePhrase('Один!'), comparablePhrase('1'));
    expect(
      comparablePhrase('Команда двадцать один'),
      comparablePhrase('Команда 21'),
    );
    expect(comparablePhrase('Сто пять'), comparablePhrase('105'));
    expect(comparablePhrase('Одна'), '1');
    expect(comparablePhrase('Двадцать две'), comparablePhrase('22'));
    expect(comparablePhrase('Световой танец'), 'световой танец');
  });

  test('validates server plans and the order of steps', () {
    final plan = CloudPhraseResolver.decodePlan({
      'status': 'execute',
      'steps': [
        ['dance', 'blink'],
        ['blink'],
      ],
    }, 'сделай световое шоу');
    expect(plan!.toJson()['steps'], [
      ['dance', 'blink'],
      ['blink'],
    ]);
    expect(
      CloudPhraseResolver.decodePlan({'status': 'command_unknown'}, 'Фраза'),
      isNull,
    );
    expect(
      () => CloudPhraseResolver.decodePlan({
        'status': 'execute',
        'steps': [
          ['invalid'],
        ],
      }, 'Фраза'),
      throwsFormatException,
    );
  });

  test('address accepts HTTPS and adds the default route', () {
    expect(
      CloudPhraseResolver.parseServerAddress(' https://example.test/ '),
      Uri.parse('https://example.test/v1/commands/resolve'),
    );
    expect(
      CloudPhraseResolver.parseServerAddress('https://example.test/custom'),
      Uri.parse('https://example.test/custom'),
    );
    for (final invalid in [
      'http://example.test',
      'https://owner:secret@example.test',
      'https://example.test/?token=secret',
      'https://example.test:99999',
    ]) {
      expect(CloudPhraseResolver.parseServerAddress(invalid), isNull);
    }
  });

  test('sends profile and text and returns the server response', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Object?>[];
    server.listen((request) async {
      requests.add((request.method, request.uri.path));
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({'status': 'chat', 'say': 'Привет с сервера!'}),
      );
      await request.response.close();
    });

    final reply = await CloudPhraseResolver.resolve(
      'demo-light',
      'Как дела?',
      endpoint: Uri.http('127.0.0.1:${server.port}', '/v1/commands/resolve'),
    );
    expect(requests, [
      ('POST', '/v1/commands/resolve'),
      {'profile_id': 'demo-light', 'text': 'Как дела?'},
    ]);
    expect(reply.message, 'Привет с сервера!');
    expect(reply.plan, isNull);
  });

  test('sessions are limited to the configured HTTPS server and lifetime', () {
    final endpoint = CloudPhraseResolver.defaultEndpoint!;
    CloudSession session(DateTime expiresAt) => CloudSession(
      origin: endpoint.origin,
      token: 'test.session',
      expiresAt: expiresAt,
      profiles: {'demo-light'},
    );
    final current = session(DateTime.now().add(const Duration(hours: 1)));
    expect(current.isActiveFor(endpoint), isTrue);
    expect(current.isActiveFor(endpoint.replace(scheme: 'http')), isFalse);
    expect(
      current.isActiveFor(endpoint.replace(host: 'example.test')),
      isFalse,
    );
    expect(current.isActiveFor(endpoint.replace(port: 9443)), isFalse);
    expect(current.isActiveFor(endpoint.replace(path: '/custom')), isFalse);
    final expired = session(
      DateTime.now().subtract(const Duration(minutes: 1)),
    );
    expect(expired.isActiveFor(endpoint), isFalse);
  });

  test('logs in and sends the session only to the same gateway', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <(String, String?, Object?)>[];
    final addresses = <Uri>[];
    server.listen((request) async {
      final path = request.uri.path;
      final token = request.headers.value('X-Toy-Session');
      requests.add((
        path,
        token,
        jsonDecode(await utf8.decoder.bind(request).join()),
      ));
      request.response.headers.contentType = ContentType.json;
      if (path == '/v1/auth/login') {
        request.response.write(
          jsonEncode({
            'access_token': 'test.session',
            'expires_in': 60,
            'profiles': ['demo-light'],
          }),
        );
      } else if (token == null) {
        request.response.statusCode = HttpStatus.unauthorized;
      } else {
        request.response.write(
          jsonEncode({'status': 'chat', 'say': 'Привет!'}),
        );
      }
      await request.response.close();
    });

    final endpoint = Uri.https('gateway.test', '/v1/commands/resolve');
    final otherEndpoint = endpoint.replace(host: 'other.test');
    final outside = Zone.current;
    await HttpOverrides.runZoned(
      () async {
        final session = await CloudPhraseResolver.signIn(
          endpoint,
          'owner',
          'example',
        );
        final reply = await CloudPhraseResolver.resolve(
          'demo-light',
          'Привет',
          endpoint: endpoint,
          session: session,
          dialogue: true,
        );
        expect(reply.message, 'Привет!');
        await expectLater(
          CloudPhraseResolver.resolve(
            'demo-dance',
            'Привет',
            endpoint: endpoint,
            session: session,
            dialogue: true,
          ),
          throwsFormatException,
        );
        await expectLater(
          CloudPhraseResolver.resolve(
            'demo-light',
            'Привет',
            endpoint: otherEndpoint,
            session: session,
            dialogue: true,
          ),
          throwsA(isA<CloudLoginRequired>()),
        );
      },
      createHttpClient:
          (context) => _LoopbackClient(
            outside.run(() => HttpClient(context: context)),
            server.port,
            addresses,
          ),
    );
    expect(addresses, [
      endpoint.replace(path: '/v1/auth/login'),
      endpoint.replace(path: '/v1/dialogue'),
      otherEndpoint,
    ]);
    expect(requests.map((request) => [request.$1, request.$2, request.$3]), [
      [
        '/v1/auth/login',
        null,
        {'username': 'owner', 'password': 'example'},
      ],
      [
        '/v1/dialogue',
        'test.session',
        {'profile_id': 'demo-light', 'text': 'Привет', 'history': []},
      ],
      [
        '/v1/commands/resolve',
        null,
        {'profile_id': 'demo-light', 'text': 'Привет'},
      ],
    ]);
  });

  for (final rejectRetry in [false, true]) {
    test(
      '401 refreshes and retries exactly once (rejectRetry=$rejectRetry)',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        const channel = MethodChannel('esp32toy/owner_keys');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final storage = <String>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          storage.add(call.method);
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final requests = <(String, String?, Object?)>[];
        final nonce = '01' * 32;
        final proof = 'ab' * 32;
        int dialogueCount = 0;
        Map<String, Object> session(String token) => {
          'access_token': token,
          'expires_in': 3600,
          'profiles': ['demo-light'],
        };
        server.listen((request) async {
          final path = request.uri.path;
          requests.add((
            path,
            request.headers.value('Authorization'),
            jsonDecode(await utf8.decoder.bind(request).join()),
          ));
          final response = request.response;
          response.headers.contentType = ContentType.json;
          final body = switch (path) {
            '/v1/pairing/start' => {
              'challenge': 'challenge',
              'nonce': nonce,
              'expires_in': 120,
            },
            '/v1/pairing/finish' => {
              ...session('old.token'),
              'refresh_token': 'refresh.one',
            },
            '/v1/auth/refresh' => {
              ...session('new.token'),
              'refresh_token': 'refresh.two',
            },
            _ => {'status': 'chat', 'say': 'Готово'},
          };
          if (path == '/v1/dialogue' && (++dialogueCount == 1 || rejectRetry)) {
            response.statusCode = 401;
          }
          response.write(jsonEncode(body));
          await response.close();
        });
        final endpoint = Uri.https('gateway.test', '/v1/commands/resolve');
        final outside = Zone.current;
        await HttpOverrides.runZoned(
          () async {
            final paired = await PairingRepository().pair(
              endpoint,
              (command, accept, timeout) async {
                final line =
                    command == 'CLOUD ID'
                        ? 'CLOUD ID esp32-demo-01'
                        : 'CLOUD PROOF $proof';
                if (command != 'CLOUD ID') {
                  expect(command, 'CLOUD NONCE $nonce');
                  expect(accept('CLOUD WAIT BUTTON'), isFalse);
                }
                expect(accept(line), isTrue);
                return line;
              },
              (_) {},
              () => true,
            );
            final result = CloudPhraseResolver.resolve(
              'demo-light',
              'Привет',
              endpoint: endpoint,
              session: paired,
              dialogue: true,
            );
            if (rejectRetry) {
              await expectLater(result, throwsFormatException);
              expect(paired.isActiveFor(endpoint), isFalse);
            } else {
              expect((await result).message, 'Готово');
            }
          },
          createHttpClient:
              (context) => _LoopbackClient(
                outside.run(() => HttpClient(context: context)),
                server.port,
                <Uri>[],
              ),
        );
        expect(requests.map((r) => r.$1), [
          '/v1/pairing/start',
          '/v1/pairing/finish',
          '/v1/dialogue',
          '/v1/auth/refresh',
          '/v1/dialogue',
        ]);
        final finish = requests[1].$3 as Map;
        expect(requests[3].$3, {
          'refresh_token': 'refresh.one',
          'verifier': finish['verifier'],
        });
        expect(requests[2].$2, 'Bearer old.token');
        expect(requests[4].$2, 'Bearer new.token');
        expect(requests[2].$3, requests[4].$3);
        expect(storage, ['write', 'write', if (rejectRetry) 'delete']);
      },
    );
  }

  test('keeps the text and steps in the same response', () {
    final reply = CloudPhraseResolver.decodeReply({
      'status': 'execute',
      'say': 'Включаю свет.',
      'steps': [
        ['dance', 'blink'],
        ['blink'],
      ],
    }, 'Сделай световое шоу');
    expect(reply.message, 'Включаю свет.');
    expect(reply.plan!.toJson()['steps'], [
      ['dance', 'blink'],
      ['blink'],
    ]);
    expect(
      CloudPhraseResolver.decodeReply({
        'status': 'command_unknown',
        'say': 'Хочешь настроить команду?',
      }, 'Фраза').message,
      'Хочешь настроить команду?',
    );
  });
}
