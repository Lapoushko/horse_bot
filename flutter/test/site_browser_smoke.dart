// Android/iOS device smoke target. Pass a test HTTPS URL via --dart-define.

import 'package:flutter/material.dart';
import 'package:connection_impl/connection_impl.dart';
import 'package:esp32_toy/site_commands.dart';

void main() {
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('Проверка браузера'))),
    ),
  );
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    const url = String.fromEnvironment('SMOKE_URL');
    final store = SiteRegistry('browser-smoke');
    await store.load();
    final card = SiteCard(
      siteId(),
      'Smoke',
      safeSite(url).toString(),
      ['test'],
      '',
      SiteRoute.local,
      true,
    );
    if (!await store.save([card])) throw StateError('Storage unavailable');
    final b = store.binding(card);
    late SiteSession session;
    session = SiteSession((s) async {
      if (s == 'SITE CLEAR') session.receive('SITE CLEAR OK');
      if (s.startsWith('SITE SET ')) session.receive('SITE SET 1 OK');
      if (s.startsWith('SITE RESULT ')) {
        debugPrint('Browser smoke: ${s.split(" ").last}');
      }
      return true;
    });
    await session.register([b], () => true);
    session.arm(1, store.execute);
    final op = '${siteId()}12345678';
    final line = 'SITE OPEN $op local 1 ${b.device} ${b.site}';
    session.receive(line);
    session.receive(line);
  });
}
