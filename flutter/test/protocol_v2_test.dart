import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:connection_impl/src/ui/owner_tcp.dart';
import 'package:connection_impl/connection_impl.dart';
import 'package:esp32_toy/board_recording.dart';
import 'package:esp32_toy/phrase_resolver.dart';

void main() {
  test('P-256 pairing validates transcript and derives owner key', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final accepted = server.first;
    final client = OwnerTcp(await Socket.connect(server.address, server.port));
    final peer = OwnerTcp(await accepted);
    addTearDown(client.close);
    addTearDown(peer.close);
    String? saved, colors;
    final login = client.login(
      null,
      (key) async {
        saved = key;
      },
      (s) {
        colors = s;
      },
    );
    final hello = await peer.take(33);
    expect(hello.first, 80);
    // Test peer has scalar 1, so the shared point is the client public key.
    final y = unhex(
      '046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
    );
    peer.socket.add(y);
    final x = await peer.take(65);
    expect(hashBytes(x), hello.sublist(1));
    final secret = x.sublist(1, 33);
    final t = [...hello, ...y, ...x];
    peer.tx = FrameCipher(derive(secret, t, 'd2c'));
    peer.rx = FrameCipher(derive(secret, t, 'c2d'));
    expect(await peer.read(), 'OPEN');
    await peer.send('PAIR COMPARE');
    await peer.send('PAIR OK');
    await login;
    expect(saved, hexBytes(derive(secret, t, 'owner')));
    expect(colors!.split(' ').length, 10);
  });
  test(
    'Standalone speech uses slot zero, handles early DONE without replay',
    () async {
      late BleMicrophone mic;
      final sent = <String>[];
      mic =
          BleMicrophone('test', (line) async {
              sent.add(line);
              if (line == 'REQUEST') {
                mic.receive('TURN Q1');
              }
              if (line.startsWith('WAV Q1 BEGIN 0 ')) {
                mic.receive('WAV ACK 0');
              }
              if (line.startsWith('WAV Q1 DATA 0 ')) {
                mic.receive('WAV ACK 46');
              }
              if (line == 'WAV Q1 END') {
                mic.receive('WAV READY 0');
                mic.receive('AUDIO PLAYING');
                mic.receive('AUDIO DONE');
              }
              return true;
            })
            ..armed = true
            ..v2 = true;
      addTearDown(mic.dispose);
      await mic.previewRecording(BoardRecording.analyze(Uint8List(2)).toWav());
      expect(sent.length, 4);
      expect(sent.last, 'WAV Q1 END');
      expect(mic.turn, isNull);
    },
  );

  test('Known ESP32 v2 login transcript and replay rejection', () {
    final k = List.generate(32, (i) => i);
    final t = [65, ...List.generate(64, (i) => i + 32)];
    final tx = derive(hashBytes(k), t, 'c2d');
    final rx = derive(hashBytes(k), t, 'd2c');
    expect(
      hexBytes(tx),
      '2da19a1b8d1ff0cd1112290f62f1cbd54b072e12415b681200f88c705cd4348e',
    );
    expect(
      hexBytes(rx),
      'd2bcd13d56559ddf5d3e1127a152d8599b8ce3f92f43255552f359a91da3b733',
    );
    expect(
      hexBytes(FrameCipher(tx).encode('OPEN')),
      '001497a75bbd80c0a121a701b543578465c824223b17',
    );
    final frame = unhex('001713375b486ded98d4e04bf15d21b80e2153857bdf77994c');
    final cipher = FrameCipher(rx);
    String decode() => utf8.decode(
      cipher.process(false, frame.sublist(2), frame.sublist(0, 2)),
    );
    expect(decode(), 'AUTH OK');
    expect(decode, throwsA(anything));
  });
  test('TCP owner login handles fragmented and coalesced frames', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final accepted = server.first;
    final client = OwnerTcp(await Socket.connect(server.address, server.port));
    final peer = OwnerTcp(await accepted);
    addTearDown(client.close);
    addTearDown(peer.close);
    final key = List.generate(32, (i) => i);
    final login = client.login(
      hexBytes(key),
      (_) async => fail('unexpected pairing'),
      (_) => fail('unexpected colors'),
    );
    final hello = await peer.take(33);
    expect(hello.first, 65);
    final r = List.generate(32, (i) => i + 1);
    peer.socket.add(r.sublist(0, 10));
    await peer.socket.flush();
    peer.socket.add(r.sublist(10));
    final t = [...hello, ...r];
    peer.tx = FrameCipher(derive(hashBytes(key), t, 'd2c'));
    peer.rx = FrameCipher(derive(hashBytes(key), t, 'c2d'));
    expect(await peer.read(), 'OPEN');
    peer.socket.add([...peer.tx.encode('AUTH OK'), ...peer.tx.encode('PONG')]);
    await login;
    expect(await client.read(), 'PONG');
  });
  for (final wifi in [false, true]) {
    test('TURN, MIC, speech slots and cancellation wifi=$wifi', () async {
      late BleMicrophone mic;
      final sent = <String>[];
      final pcm = Uint8List(wifi ? 384 : 72);
      final wav = BoardRecording.analyze(Uint8List(500)).toWav();
      final received = <int>[];
      mic = BleMicrophone('test', (line) async {
        sent.add(line);
        void reply(String s) => scheduleMicrotask(() => mic.receive(s));
        if (line == 'CAPS') {
          reply('CAPS 2 WIFI=1 WAV=1 SAY=1 TURN=1 MTU=185 CHUNK=300');
        } else if (line == 'PROTO 2' || line == 'AUDIO DIALOG') {
          reply('$line OK');
        } else if (line == 'REQUEST') {
          reply('TURN Q9');
        } else if (line.startsWith('MIC READ')) {
          reply(
            line.endsWith(' 0')
                ? 'MIC DATA 3 0 ${base64Encode(pcm)}'
                : 'MIC EOF',
          );
        } else if (line.startsWith('WAV M3 BEGIN')) {
          reply('WAV ACK 0');
        } else if (line.startsWith('WAV M3 DATA')) {
          final parts = line.split(' ');
          expect(int.parse(parts[3]), received.length);
          received.addAll(base64Decode(parts.last));
          reply('WAV ACK ${received.length}');
        } else if (line == 'WAV M3 END') {
          reply('WAV READY 1');
        } else if (line.startsWith('{')) {
          final m = jsonDecode(line);
          expect(m['turn'], 'M3');
          expect(m['clips'], [1]);
          expect(m['steps'][0], ['blink', 'say']);
          reply('AUDIO DONE');
          reply('PLAN ${m['id']} PLAN DONE');
        }
        return true;
      }, wifi: wifi);
      addTearDown(mic.dispose);
      await mic.negotiate();
      final samples = pcm.length ~/ 2;
      final state =
          'MIC ready id=3 armed=1 rate=16000 samples=$samples capacity=1920000';
      mic.receive('STATUS $state');
      mic.receive(state);
      expect(sent.length, 3);
      final recording = mic.recordings.first;
      mic.receive('TURN M3');
      expect(await recording, pcm);
      final reply = CloudPhraseResolver.decodeReply({
        'status': 'execute',
        'steps': [
          ['blink', 'say'],
          ['dance'],
        ],
        'say': 'тест',
      }, 'тест');
      await mic.perform(mic.replyGeneration, reply.voiceSteps!, [wav]);
      expect(received, wav);
      final g = await mic.request();
      mic.receive('AUDIO STOPPED');
      await mic.perform(g, [
        ['blink'],
      ], []);
      expect(sent.last, 'REQUEST');
    });
  }
}
