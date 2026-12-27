import 'package:connection_impl/connection_impl.dart';
import 'package:esp32_toy/toy_volume_control.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final wifi in [true, false]) {
    test('WiFi=$wifi: reconnect, BOOT and command isolation', () async {
      for (final initial in [83, 0]) {
        final sent = <String>[];
        late ToyConnectionController mic;
        mic = ToyConnectionController('board', (line) async {
          sent.add(line);
          if (line == 'CAPS') {
            mic.receive('CAPS 2 VOL=1');
          } else if (line == 'AUDIO STATUS') {
            mic.receive('AUDIO idle volume=$initial mode=dialog');
          } else if (!line.startsWith('AUDIO VOLUME')) {
            mic.receive('$line OK');
          }
          return true;
        }, wifi: wifi);
        await mic.negotiate();
        expect(mic.speaker.value, initial);
        expect(sent.last, 'AUDIO STATUS');
        expect(sent.where((s) => s.startsWith('AUDIO VOLUME')), isEmpty);
        mic.speaker.change(75);
        expect(sent.last, 'AUDIO VOLUME 75');
        final n = sent.length;
        mic.receive('VOL CHANGED 80');
        expect(mic.speaker.value, 80);
        mic.receive('AUDIO playing volume=75 mode=local');
        expect(mic.speaker.value, 80);
        expect(sent.length, n);
        expect(mic.dialog, true);
        mic.dispose();
      }
    });
  }
  testWidgets('one outstanding request, throttle, latest value and BOOT', (
    tester,
  ) async {
    final commands = <String>[];
    final v = ToyVolume((s) async {
      commands.add(s);
      return true;
    });
    v.start();
    v.receive('AUDIO recording mode=local volume=83');
    v.change(60);
    v.change(50);
    v.change(40);
    expect(v.value, 40);
    await tester.pump(const Duration(milliseconds: 200));
    expect(commands.length, 2);
    v.receive('VOL CHANGED 39');
    v.change(35);
    expect(commands.length, 2);
    v.receive('AUDIO waiting volume=60 mode=dialog');
    expect(commands.last, 'AUDIO VOLUME 35');
    v.receive('AUDIO upload volume=35 mode=dialog');
    v.change(12);
    v.change(13);
    await tester.pump(const Duration(milliseconds: 149));
    expect(commands.length, 3);
    await tester.pump(const Duration(milliseconds: 1));
    expect(commands.last, 'AUDIO VOLUME 13');
    v.receive('AUDIO ERR volume');
    expect(v.value, 35);
    expect(v.error, isNotNull);
    v.change(100);
    v.dispose();
    await tester.pump(const Duration(seconds: 4));
    expect(commands.length, 4);
  });
  testWidgets('compact and full controls share mute and restore', (
    tester,
  ) async {
    late ToyVolume v;
    v = ToyVolume((s) async {
      final level = s == 'AUDIO STATUS' ? 83 : int.parse(s.split(' ').last);
      v.receive('AUDIO playing volume=$level mode=dialog');
      return true;
    });
    v.start();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [ToyVolumeControl(v), ToyVolumeControl(v, compact: true)],
          ),
        ),
      ),
    );
    expect(find.text('83%'), findsNWidgets(2));
    await tester.tap(find.text('Без звука'));
    await tester.pumpAndSettle();
    expect(find.text('0%'), findsNWidgets(2));
    await tester.tap(find.text('Вернуть 83%'));
    await tester.pumpAndSettle();
    expect(v.value, 83);
    v.receive('VOL CHANGED 10');
    await tester.pumpAndSettle();
    expect(find.text('10%'), findsNWidgets(2));
    v.dispose();
  });
}
