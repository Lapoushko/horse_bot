import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:esp32_toy/site_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:connection_impl/connection_impl.dart';
import 'package:esp32_toy/site_commands.dart';

const op = '0123456789abcdef0123456789abcdef';
const binding = (device: 'phone', site: 'map', route: SiteRoute.hybrid);
const open = 'SITE OPEN $op local 1 phone map';
SiteCard card() => SiteCard(
  siteId(),
  'Ёлка 25',
  'https://example.org/map',
  ['Покажи карту', 'Запусти карту'],
  '',
  SiteRoute.hybrid,
  true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final memory = <String, String>{};
  setUp(() {
    memory.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('esp32toy/owner_keys'), (
          call,
        ) async {
          final id = call.arguments['id'] as String;
          if (call.method == 'write') {
            memory[id] = call.arguments['key'];
            return null;
          }
          return memory[id];
        });
  });
  testWidgets(
    'empty state, enabled permissions, search and delete confirmation',
    (tester) async {
      final store = SiteRegistry('ui');
      await store.load();
      await tester.pumpWidget(
        MaterialApp(home: SitePage(store, (c) async {}, supported: true)),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Добавьте первый'), findsOneWidget);
      await store.save([card()]);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'xxx');
      await tester.pump();
      expect(find.text('Совпадений нет'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      final del = find.byTooltip('Удалить сайт');
      await tester.ensureVisible(del);
      await tester.tap(del);
      await tester.pumpAndSettle();
      expect(store.cards.length, 1);
      await tester.tap(find.text('Удалить'));
      await tester.pumpAndSettle();
      expect(store.cards, isEmpty);
    },
  );
  test(
    'M turn from microphone goes directly to plan without REQUEST',
    () async {
      late ToyConnectionController mic;
      int? id;
      var launches = 0;
      mic = ToyConnectionController('board', (line) async {
        if (line.startsWith('{')) {
          final data = jsonDecode(line);
          expect(data['turn'], 'M7');
          id = data['id'];
          mic.receive(open);
        } else if (line.startsWith('SITE RESULT ')) {
          mic.receive('PLAN $id PLAN DONE');
        } else {
          expect(line, isNot('REQUEST'));
          mic.receive(switch (line) {
            'CAPS' => 'CAPS 2 SITE=1',
            'SITE SET 1 phone map hybrid' => 'SITE SET 1 OK',
            'MIC READ 7 0' => 'MIC DATA 7 0 AQI=',
            'MIC READ 7 1' => 'MIC EOF',
            _ => '$line OK',
          });
        }
        return true;
      });
      addTearDown(mic.dispose);
      await mic.negotiate();
      await mic.registerSites([binding]);
      final rec = mic.micRecordings.first;
      mic.receive(
        'MIC ready id=7 armed=1 rate=16000 samples=1 capacity=1920000',
      );
      mic.receive('TURN M7');
      final recording = await rec.timeout(const Duration(seconds: 2));
      await mic.perform(
        recording.generation,
        [
          ['open_site'],
        ],
        [],
        siteSlot: 1,
        dispatch: (b, o, p, live) async {
          launches++;
          return SiteResult.ok;
        },
      );
      expect(launches, 1);
    },
  );
  test('revocation while reserving prevents dispatch', () async {
    int calls = 0;
    final store = SiteRegistry(
      'revoke',
      foreground: () => true,
      openBrowser: (uri) async {
        calls++;
        return true;
      },
    );
    await store.load();
    final c = card();
    await store.save([c]);
    final operation = store.execute(store.binding(c), op, 'local', () => true);
    scheduleMicrotask(store.revoke);
    expect(await operation, SiteResult.denied);
    expect(calls, 0);
  });
  test('exact phrase, ambiguity, inactive and no fuzzy match', () {
    final a = card();
    expect(a.matches(' ОТКРОЙ... елка   двадцать пять!'), true);
    expect(a.matches('Покажи, карту!'), true);
    expect(a.matches('Покажи карту сейчас'), false);
    expect(
      [a, card(), a.toggle(false)].where((c) => c.matches('ёлка 25')).length,
      2,
    );
  });
  test('only HTTPS without credentials and controls', () {
    for (final s in [
      'javascript:1',
      'data:abc',
      'file:///tmp',
      'http://example.org',
      'https://a:b@example.org',
      'https://@example.org',
      'https://a\\b',
      'https://bad host',
      'https://a/%0a',
      'https://a:70000',
      'https://-bad.org',
      'https:///a',
    ]) {
      expect(() => safeSite(s), throwsFormatException, reason: s);
    }
    expect(safeSite('https://example.org:443/page?q=1').host, 'example.org');
    expect(SiteJob(op, binding, 10).envelope().containsKey('url'), false);
  });
  test(
    'only OPEN executes, duplicate and reconnect; real Q turn and plan done',
    () async {
      for (final wifi in [true, false]) {
        late ToyConnectionController mic;
        int launches = 0;
        final log = <String>[];
        mic = ToyConnectionController('test', (line) async {
          log.add(line);
          if (line.startsWith('{')) {
            final m = jsonDecode(line);
            expect(m['turn'], 'Q41');
            expect(m['sites'], [1]);
            expect(line.contains('https:'), false);
            final id = m['id'];
            mic.receive('PLAN $id ACK steps=1');
            mic.receive('PLAN $id START step=1 action=open_site');
            expect(launches, 0);
            mic.receive(open);
            mic.receive(open);
          } else if (line.startsWith('SITE RESULT ')) {
            expect(line, 'SITE RESULT $op local OK');
            mic.receive('SITE RESULT OK');
            final id =
                jsonDecode(log.firstWhere((s) => s.startsWith('{')))['id'];
            mic.receive('PLAN $id PLAN DONE');
          } else {
            mic.receive(switch (line) {
              'CAPS' => 'CAPS 2 SITE=1',
              'SITE SET 1 phone map hybrid' => 'SITE SET 1 OK',
              'REQUEST' => 'TURN Q41',
              _ => '$line OK',
            });
          }
          return true;
        }, wifi: wifi);
        await mic.negotiate();
        await mic.registerSites([binding]);
        final g = await mic.request();
        await mic.perform(
          g,
          [
            ['open_site'],
          ],
          [],
          siteSlot: 1,
          dispatch: (b, o, path, current) async {
            launches++;
            return SiteResult.ok;
          },
        );
        expect(launches, 1);
        expect(mic.turn, isNull);
        expect(log.contains('SITE CLEAR'), true);
        mic.dispose();
      }
    },
  );
  test('32 slots, no changes during TURN', () async {
    late SiteSession session;
    session = SiteSession((s) async {
      session.receive(
        s == 'SITE CLEAR' ? 'SITE CLEAR OK' : 'SITE SET ${s.split(" ")[2]} OK',
      );
      return true;
    });
    final entries = List.generate(
      32,
      (i) => (device: 'phone', site: 's$i', route: SiteRoute.local),
    );
    await session.register(entries, () => true);
    expect(session.slot(entries.last), 32);
    await expectLater(
      session.register([...entries, binding], () => true),
      throwsFormatException,
    );
    await expectLater(
      session.register(entries, () => false),
      throwsFormatException,
    );
  });
  for (final outcome in SiteResult.values) {
    test('hybrid requires explicit second OPEN after $outcome', () async {
      late SiteSession s;
      final paths = <String>[];
      s = SiteSession((line) async {
        if (line == 'SITE CLEAR') s.receive('SITE CLEAR OK');
        if (line.startsWith('SITE SET ')) s.receive('SITE SET 1 OK');
        return true;
      });
      await s.register([binding], () => true);
      s.arm(1, (b, o, path, live) async {
        paths.add(path);
        return outcome;
      });
      s.receive(open);
      await Future<void>.delayed(Duration.zero);
      expect(paths, ['local']);
      s.receive(open.replaceFirst('local', 'cloud'));
      await Future<void>.delayed(Duration.zero);
      expect(
        paths,
        outcome == SiteResult.unavailable ? ['local', 'cloud'] : ['local'],
      );
    });
  }
  test('cancel before browser dispatch, mismatch and stale events', () async {
    late SiteSession s;
    final output = <String>[];
    s = SiteSession((line) async {
      output.add(line);
      if (line == 'SITE CLEAR') s.receive('SITE CLEAR OK');
      if (line.startsWith('SITE SET ')) s.receive('SITE SET 1 OK');
      return true;
    });
    await s.register([binding], () => true);
    int launches = 0;
    s.arm(1, (b, o, p, live) async {
      await Future<void>.delayed(Duration.zero);
      if (live()) launches++;
      return SiteResult.ok;
    });
    s.receive(open.replaceFirst('phone', 'other'));
    expect(output.last.endsWith('DENIED'), true);
    s.receive(open);
    s.receive(open.replaceFirst('OPEN', 'CANCEL'));
    s.receive(open);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(launches, 0);
    expect(output.last.endsWith('DENIED'), true);
  });
  test(
    'durable reservation, denied revocation and no retry on unknown',
    () async {
      int calls = 0;
      SiteRegistry registry() => SiteRegistry(
        'scope',
        foreground: () => true,
        openBrowser: (uri) async {
          calls++;
          throw TimeoutException('test');
        },
      );
      final a = registry();
      await a.load();
      final c = card();
      await a.save([c]);
      final b = a.binding(c);
      expect(await a.execute(b, op, 'local', () => true), SiteResult.unknown);
      final next = registry();
      await next.load();
      expect(
        await next.execute(b, op, 'local', () => true),
        SiteResult.unknown,
      );
      expect(calls, 1);
      await next.save([]);
      expect(await next.execute(b, op, 'local', () => true), SiteResult.denied);
    },
  );
  test('background, unavailable cloud and wrong owner cannot launch', () async {
    final a = SiteRegistry('one', foreground: () => false);
    final b = SiteRegistry('two', foreground: () => true);
    await a.load();
    await b.load();
    final c = card();
    await a.save([c]);
    await b.save([c]);
    expect(
      await a.execute(a.binding(c), op, 'local', () => true),
      SiteResult.unavailable,
    );
    expect(
      await a.execute(a.binding(c), op, 'cloud', () => true),
      SiteResult.unavailable,
    );
    expect(
      await b.execute(a.binding(c), op, 'local', () => true),
      SiteResult.denied,
    );
  });
}
