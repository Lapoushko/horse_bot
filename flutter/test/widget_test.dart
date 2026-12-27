import 'dart:async';
import 'dart:io';

import 'package:connection_api/connection_api.dart';
import 'package:connection_impl/connection_impl.dart';
import 'package:database/database.dart';
import 'package:esp32_toy/main.dart';
import 'package:esp32_toy/phrase_resolver.dart';
import 'package:profiles_api/profiles_api.dart';
import 'package:profiles_impl/profiles_impl.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';

class _MemoryStore implements ToyProfilesRepository {
  List<ToyProfile> profiles = demoProfiles;
  Future<void>? pendingSave;
  int saves = 0;

  @override
  Future<List<ToyProfile>> load() async => profiles;

  @override
  Future<void> save(List<ToyProfile> profiles) async {
    saves++;
    await pendingSave;
    this.profiles = profiles;
  }
}

class _MemoryServerStorage extends ProfileDatabase {
  String? address;

  @override
  Future<String?> readServerAddress() async => address;

  @override
  Future<void> saveServerAddress(String address) async {
    this.address = address;
  }
}

const _testBoard = (id: '12:34:56:78:90:AB', name: 'Toy-Test');

class _TestBluetooth extends BleConnectionViewModel {
  Completer<bool>? handshake;
  List<ToyBleDevice> _devices = [];
  int scans = 0;
  bool _ready = false;

  @override
  bool get hasBoard => _ready;

  @override
  List<ToyBleDevice> get devices => _devices;

  @override
  Future<void> startScan() async {
    scans++;
    _devices = [_testBoard];
    notifyListeners();
  }

  @override
  Future<bool> connect(ToyBleDevice selected) async {
    device = selected;
    final pending = handshake = Completer<bool>();
    notifyListeners();
    final connected = await pending.future;
    _ready = connected;
    if (!connected) device = null;
    notifyListeners();
    return connected;
  }
}

void _mockEmptyCredentialStore(WidgetTester tester) {
  const channel = MethodChannel('esp32toy/owner_keys');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (_) async => null);
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

void main() {
  test('local storage replaces the profile snapshot and restores it', () async {
    final folder = await Directory.systemTemp.createTemp('esp32-toy-test-');
    addTearDown(() => folder.delete(recursive: true));
    final store = LocalProfilesRepository(
      ProfileDatabase(directory: () async => folder),
    );
    final profiles = await store.load();

    await store.save(profiles);
    await store.save([
      profiles.first.copyWith(
        voice: ToyVoice.calm,
        style: ConversationStyle.concise,
        preferredTransport: ToyTransport.wifi,
        bluetoothDevice: _testBoard,
      ),
      profiles.last,
    ]);

    final restored = await store.load();
    expect(restored.map((profile) => profile.id), ['demo-light', 'demo-dance']);
    expect(restored.first.voice, ToyVoice.calm);
    expect(restored.first.style, ConversationStyle.concise);
    expect(restored.first.preferredTransport, ToyTransport.wifi);
    expect(restored.first.bluetoothDevice, _testBoard);
    expect(restored.last.bluetoothDevice, isNull);
    expect(
      restored.first.commands.first.toJson(),
      profiles.first.commands.first.toJson(),
    );
  });

  test('uses the published gateway after upgrading the server setting', () async {
    final folder = await Directory.systemTemp.createTemp('esp32-toy-server-');
    addTearDown(() => folder.delete(recursive: true));
    final database = ProfileDatabase(directory: () async => folder);
    final legacy = File(
      '${folder.path}${Platform.pathSeparator}toy_server_url.txt',
    );
    await legacy.writeAsString('https://old.example/v1/commands/resolve');

    expect(await database.readServerAddress(), isNull);
    expect(
      CloudPhraseResolver.defaultEndpoint.toString(),
      'https://toy.example.invalid/v1/commands/resolve',
    );
    const updated = 'https://new.example/v1/commands/resolve';
    await database.saveServerAddress(updated);
    final reopened = ProfileDatabase(directory: () async => folder);
    expect(await reopened.readServerAddress(), updated);
  });

  testWidgets('settings and saved commands belong to the selected toy', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = _MemoryStore();
    await tester.pumpWidget(
      ToyApp(repository: store, serverStorage: _MemoryServerStorage()),
    );
    await tester.pumpAndSettle();
    expect(find.text('Настройки игрушки'), findsOneWidget);
    expect(find.text('demo-light'), findsOneWidget);

    Future<void> choose(Finder dropdown, String label) async {
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }

    await choose(find.byKey(const ValueKey('Голос')), 'Спокойный');
    await choose(find.byKey(const ValueKey('Стиль общения')), 'Краткий');
    expect(store.profiles.first.voice, ToyVoice.calm);
    expect(store.profiles.first.style, ConversationStyle.concise);

    await choose(find.byKey(const Key('profile-selector')), 'Танец');
    expect(find.text('demo-dance'), findsOneWidget);
    expect(find.text('Звонкий'), findsOneWidget);

    await tester.tap(find.text('Связь'));
    await tester.pumpAndSettle();
    await choose(find.byKey(const ValueKey('Способ подключения')), 'Wi-Fi');
    expect(store.profiles.last.preferredTransport, ToyTransport.wifi);
    expect(store.profiles.first.preferredTransport, isNull);

    await tester.tap(find.text('Команды'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Новая команда'),
      160,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Новая команда'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'Потанцуй!');
    await tester.tap(find.text('Мигать огнями'));
    await tester.tap(find.text('Сохранить команду'));
    await tester.pumpAndSettle();
    expect(find.text('У этого профиля уже есть такая фраза'), findsOneWidget);

    await tester.enterText(find.byType(TextFormField), 'Мигни дважды');
    await tester.ensureVisible(find.text('Добавить шаг'));
    await tester.tap(find.text('Добавить шаг'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Мигать огнями').last);
    await tester.tap(find.text('Мигать огнями').last);
    await tester.tap(find.text('Сохранить команду'));
    await tester.pumpAndSettle();

    expect(find.text('Мигни дважды'), findsOneWidget);
    expect(store.profiles.last.commands.last.toJson(), {
      'phrase': 'Мигни дважды',
      'steps': [
        ['blink'],
        ['blink'],
      ],
    });
    expect(store.profiles.first.commands, hasLength(1));
    expect(find.byKey(const Key('profile-selector')), findsNothing);
    final delete = find.byTooltip('Удалить команду').last;
    await tester.ensureVisible(delete);
    await tester.tap(delete);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Удалить'));
    await tester.pumpAndSettle();
    expect(find.text('Мигни дважды'), findsNothing);
    expect(store.profiles.first.commands, hasLength(1));
  });

  testWidgets(
    'binds after a successful handshake and reconnects without a scan',
    (tester) async {
      final store =
          _MemoryStore()
            ..profiles = [
              demoProfiles.first.copyWith(
                preferredTransport: ToyTransport.bluetooth,
              ),
              demoProfiles.last,
            ];
      final storage = _MemoryServerStorage();
      final firstLink = _TestBluetooth();
      final secondLink = _TestBluetooth();

      Future<void> openConnection(_TestBluetooth bluetooth) async {
        await tester.pumpWidget(
          ToyApp(
            repository: store,
            serverStorage: storage,
            createBle: () => bluetooth,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Связь'));
        await tester.pumpAndSettle();
      }

      await openConnection(firstLink);
      await tester.tap(find.text('Найти игрушку'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Подключить'));
      await tester.pumpAndSettle();
      firstLink.handshake!.complete(false);
      await tester.pumpAndSettle();
      expect(store.saves, 0);
      expect(find.text('Мои команды'), findsNothing);

      await tester.tap(find.text('Подключить'));
      await tester.pumpAndSettle();
      expect(store.saves, 0);
      final save = Completer<void>();
      store.pendingSave = save.future;
      firstLink.handshake!.complete(true);
      await tester.pumpAndSettle();
      expect(store.saves, 1);
      expect(store.profiles.first.bluetoothDevice, isNull);
      expect(find.text('Мои команды'), findsNothing);
      save.complete();
      await tester.pumpAndSettle();
      expect(store.profiles.first.bluetoothDevice, _testBoard);
      expect(store.profiles.last.bluetoothDevice, isNull);
      expect(find.text('Мои команды'), findsOneWidget);
      expect(find.text('Новая команда'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await openConnection(secondLink);
      expect(find.text('Привязана к профилю'), findsOneWidget);
      await tester.tap(find.text('Подключить'));
      await tester.pumpAndSettle();
      expect(secondLink.device, _testBoard);
      expect(find.text('Мои команды'), findsNothing);
      secondLink.handshake!.complete(true);
      await tester.pumpAndSettle();
      expect(secondLink.scans, 0);
      expect(store.saves, 1);
      expect(find.text('Мои команды'), findsOneWidget);
    },
  );

  testWidgets(
    'restores stored login for the saved server and removes it on sign-out',
    (tester) async {
      final endpoint = Uri.https('owner.example', '/v1/commands/resolve');
      const channel = MethodChannel('esp32toy/owner_keys');
      final messenger = tester.binding.defaultBinaryMessenger;
      final events = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if ((call.arguments as Map)['id'] ==
            'toy-cloud@https://owner.example') {
          return null;
        }
        expect(call.arguments, {'id': 'server@https://owner.example'});
        events.add(call.method);
        return call.method == 'read' ? '["owner","saved-password"]' : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        ToyApp(
          repository: _MemoryStore(),
          serverStorage: _MemoryServerStorage()..address = endpoint.toString(),
          signIn: (address, user, password) async {
            expect(
              (address, user, password),
              (endpoint, 'owner', 'saved-password'),
            );
            return CloudSession(
              origin: endpoint.origin,
              token: 'test.session',
              expiresAt: DateTime.now().add(const Duration(hours: 1)),
              profiles: {'demo-light'},
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Команды'));
      await tester.pumpAndSettle();
      final logout = find.text('Выйти из аккаунта сервера');
      await tester.ensureVisible(logout);
      await tester.tap(logout);
      await tester.pumpAndSettle();
      expect(events, ['read', 'delete']);
      expect(find.text('Войти на сервер'), findsOneWidget);
    },
  );

  testWidgets('signs in at the entered address before sending a phrase', (
    tester,
  ) async {
    _mockEmptyCredentialStore(tester);
    final address = Uri.https('gateway.example', '/v1/commands/resolve');
    final ownerSession = CloudSession(
      origin: address.origin,
      token: 'test.session',
      expiresAt: DateTime.now().add(const Duration(hours: 1)),
      profiles: {'demo-light'},
    );
    var sent = 0;
    var loginAttempts = 0;
    await tester.pumpWidget(
      ToyApp(
        repository: _MemoryStore(),
        serverStorage: _MemoryServerStorage()..address = address.toString(),
        signIn: (endpoint, username, password) async {
          expect(endpoint, address);
          expect(username, 'my-login');
          loginAttempts++;
          if (password != 'my-password') {
            throw const FormatException('Проверь логин и пароль.');
          }
          return ownerSession;
        },
        requestPhrase: (
          profile,
          phrase, {
          endpoint,
          session,
          dialogue = false,
        }) async {
          sent++;
          expect(session, ownerSession);
          expect(endpoint, address);
          return const CloudPhraseReply(message: 'Ответ из облака.');
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Команды'));
    await tester.pumpAndSettle();
    final signIn = find.text('Войти на сервер');
    await tester.ensureVisible(signIn);
    await tester.tap(signIn);
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    final fields = find.descendant(
      of: dialog,
      matching: find.byType(TextField),
    );
    expect(find.text(address.origin), findsOneWidget);
    await tester.enterText(fields.at(0), 'my-login');
    await tester.enterText(fields.at(1), 'wrong');
    await tester.tap(find.text('Войти'));
    await tester.pumpAndSettle();
    expect(find.text('Проверь логин и пароль.'), findsOneWidget);
    await tester.enterText(fields.at(1), 'my-password');
    await tester.tap(find.text('Войти'));
    await tester.pumpAndSettle();
    expect(loginAttempts, 2);
    expect(sent, 0);
    expect(find.text('Вход на сервер выполнен.'), findsOneWidget);
    expect(find.text("Отправить на сервер"), findsNothing);
  });
}
