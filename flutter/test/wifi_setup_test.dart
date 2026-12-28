import 'package:connection_impl/connection_impl.dart';
import 'package:esp32_toy/wifi_setup_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const online =
    'NET STATUS online count=1 active=0 result=saved ip=192.0.2.1 internet=ok';
const offline =
    'NET STATUS offline count=0 active=-1 result=idle ip=0.0.0.0 internet=unknown';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('UTF8 and significant spaces; reject invalid SSID and password', () {
    expect(WifiSetup.label(WifiSetup.ssid(' Дом ')), ' Дом ');
    expect(WifiSetup.password(' 123456 '), '2031323334353620');
    expect(WifiSetup.password('A' * 64).length, 128);
    for (final s in ['', 'x' * 33, 'я' * 17, 'a\u0000b']) {
      expect(() => WifiSetup.ssid(s), throwsFormatException);
    }
    for (final s in ['short', 'x' * 64, 'пароль123', '12345678\n']) {
      expect(() => WifiSetup.password(s), throwsFormatException);
    }
  });
  for (final caps in ['NET=1', 'NET=0', 'XNET=1']) {
    test('BLE authenticated capability $caps and independent events', () async {
      const keys = MethodChannel('esp32toy/owner_keys');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(keys, (call) async => 'a' * 64);
      addTearDown(() => messenger.setMockMethodCallHandler(keys, null));
      late ToyConnectionController mic;
      mic = ToyConnectionController('test', (cmd) async {
        switch (cmd) {
          case 'PAIR STATUS':
            mic.receive('PAIR LINKED');
          case 'AUTH':
            mic.receive('AUTH READY');
          case 'CAPS':
            mic.receive('CAPS 2 VOL=1 $caps');
          case 'AUDIO STATUS':
            mic.receive('AUDIO idle volume=40 mode=dialog');
          case 'NET STATUS':
            mic.receive('VOL CHANGED 55');
            mic.receive('AUDIO PLAYING');
            mic.receive(online);
          case 'NET SAVED 0':
            mic.receive('NET SAVED 0 41');
          default:
            mic.receive(cmd.startsWith('AUTH KEY ') ? 'AUTH OK' : '$cmd OK');
        }
        return true;
      });
      addTearDown(mic.dispose);
      await mic.enable();
      expect(mic.armed, true);
      expect(mic.networks != null, caps == 'NET=1');
      if (mic.networks case final net?) {
        expect(await net.refresh(), true);
        expect(net.current, '41');
        expect(mic.speaker.value, 55);
      }
    });
  }
  test('first pairing enables NET after physical confirmation', () async {
    const keys = MethodChannel('esp32toy/owner_keys');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(keys, (call) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(keys, null));
    late ToyConnectionController mic;
    mic = ToyConnectionController('test', (s) async {
      if (s == 'PAIR') mic.receive('PAIR WAIT BUTTON');
      mic.receive(switch (s) {
        'PAIR STATUS' => 'PAIR UNLINKED',
        'PAIR' => 'PAIR READY',
        'CAPS' => 'CAPS 2 NET=1',
        'NET STATUS' => offline,
        _ => s.startsWith('PAIR KEY ') ? 'PAIR OK' : '$s OK',
      });
      return true;
    });
    addTearDown(mic.dispose);
    await mic.enable();
    expect(mic.firstPair, true);
    expect(await mic.networks!.refresh(), true);
  });
  test('cancel pending join and reread saved networks', () async {
    late WifiSetup net;
    var cancelled = false;
    net = WifiSetup((cmd) async {
      if (cmd == 'NET CANCEL') cancelled = true;
      net.receive(switch (cmd) {
        'NET USE 41' => 'NET JOINING',
        'NET CANCEL' => 'NET CANCELLED',
        'NET STATUS' =>
          cancelled ? offline : offline.replaceFirst('idle', 'pending'),
        _ => 'NET ERR command',
      });
      return true;
    });
    final op = net.connect('41');
    net.cancel();
    expect(await op, false);
    expect(cancelled, true);
    expect(net.result, 'idle');
  });
  test('TCP never enables NET', () async {
    late ToyConnectionController mic;
    mic = ToyConnectionController('test', (s) async {
      mic.receive(s == 'CAPS' ? 'CAPS 2 NET=1' : '$s OK');
      return true;
    }, wifi: true);
    await mic.negotiate();
    expect(mic.networks, isNull);
    mic.dispose();
  });
  test('scan, raw SSID, join, check, forget and reset', () async {
    late WifiSetup net;
    var saved = false;
    net = WifiSetup((cmd) async {
      net.receive(switch (cmd) {
        'NET SCAN' => 'NET SCANNING',
        'NET COUNT' => 'NET COUNT 2',
        'NET AP 0' => 'NET AP 0 -41 psk FF',
        'NET AP 1' => 'NET AP 1 -82 unsupported -',
        'NET JOIN FF 2031323334353620' => () {
          saved = true;
          return 'NET JOINING';
        }(),
        'NET STATUS' => saved ? online : offline,
        'NET SAVED 0' => 'NET SAVED 0 FF',
        'NET CHECK' => 'NET CHECKING',
        'NET FORGET FF' => () {
          saved = false;
          return 'NET FORGOT';
        }(),
        'NET RESET CONFIRM' => 'NET RESET OK',
        _ => 'NET ERR command',
      });
      return true;
    });
    expect(await net.scan(), true);
    expect(net.found.last.supported, false);
    expect(net.found.first.signal, -41);
    expect(await net.connect(net.found.first.hex, pass: ' 123456 '), true);
    expect(net.current, 'FF');
    expect(await net.check(), true);
    expect(await net.forget('FF'), true);
    expect(net.saved, isEmpty);
    expect(await net.reset(), true);
  });
  for (final status in [online, online.replaceFirst('saved', 'timeout')]) {
    test('reject fallback to previous network $status', () async {
      late WifiSetup net;
      var uses = 0;
      net = WifiSetup((s) async {
        if (s == 'NET USE 42') uses++;
        net.receive(
          s == 'NET USE 42'
              ? 'NET JOINING'
              : s == 'NET STATUS'
              ? status
              : 'NET SAVED 0 41',
        );
        return true;
      });
      expect(await net.connect('42'), false);
      expect(net.current, '41');
      expect(uses, 1);
    });
  }
  test('no concurrent writes, no retry after disconnect', () async {
    var writes = 0;
    final net = WifiSetup((s) async {
      writes++;
      return true;
    });
    final first = net.connect('41');
    expect(await net.reset(), false);
    net.close();
    expect(await first, false);
    expect(writes, 1);
  });
  testWidgets('hidden password, visibility and reset confirmation', (
    tester,
  ) async {
    late WifiSetup net;
    var resets = 0;
    net = WifiSetup((s) async {
      if (s == 'NET RESET CONFIRM') resets++;
      net.receive(
        s == 'NET STATUS'
            ? online
            : s == 'NET SAVED 0'
            ? 'NET SAVED 0 41'
            : 'NET RESET OK',
      );
      return true;
    });
    await tester.pumpWidget(MaterialApp(home: WifiSetupPage(net)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Скрытая сеть'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).obscureText,
      true,
    );
    await tester.tap(find.byTooltip('Показать пароль'));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField).last).obscureText,
      false,
    );
    await tester.tap(find.text('Отмена'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Сбросить настройки Wi-Fi'));
    await tester.tap(find.text('Сбросить настройки Wi-Fi'));
    await tester.pumpAndSettle();
    expect(resets, 0);
    await tester.tap(find.text('Сбросить'));
    await tester.pumpAndSettle();
    expect(resets, 1);
  });
}
