import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:connection_impl/connection_impl.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart';
import 'phrase_resolver.dart';

String siteId() {
  final rng = Random.secure();
  return List.generate(
    12,
    (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

Uri safeSite(String value) {
  const bad = FormatException(
    'Введите HTTPS-адрес без логина, пароля и пробелов.',
  );
  if (value.length > 2048 ||
      RegExp(
        r'[\s\\\x00-\x1f\x7f]|%(?:0[0-9a-f]|1[0-9a-f]|7f)',
        caseSensitive: false,
      ).hasMatch(value)) {
    throw bad;
  }
  final u = Uri.tryParse(value);
  if (u == null ||
      u.scheme != 'https' ||
      !u.hasAuthority ||
      u.authority.contains('@') ||
      u.userInfo.isNotEmpty ||
      u.port < 1 ||
      u.port > 65535 ||
      !RegExp(
        r'^https://[^/@?#]+(?:[/?#]|$)',
        caseSensitive: false,
      ).hasMatch(value) ||
      u.host.length > 253 ||
      u.host
          .split('.')
          .any(
            (part) =>
                !RegExp(
                  r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
                ).hasMatch(part),
          )) {
    throw bad;
  }
  return u;
}

String sitePhrase(String s) =>
    comparablePhrase(s).replaceFirst(RegExp(r'^открой '), '');

enum ActionKind { openSite, launchApp, smartHome, sound, sequence }

class SiteCard {
  SiteCard(
    this.id,
    this.name,
    this.url,
    this.phrases,
    this.reply,
    this.route,
    this.enabled,
  );
  final String id, name, url, reply;
  final List<String> phrases;
  final SiteRoute route;
  final bool enabled;
  ActionKind get kind => ActionKind.openSite;
  bool matches(String input) {
    final key = sitePhrase(input);
    return enabled &&
        key.isNotEmpty &&
        [name, ...phrases].any((p) => sitePhrase(p) == key);
  }

  SiteCard toggle(bool on) =>
      SiteCard(siteId(), name, url, phrases, reply, route, on);
  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'phrases': phrases,
    'reply': reply,
    'route': route.name,
    'enabled': enabled,
  };
  factory SiteCard.read(Map m) => SiteCard(
    m['id'],
    m['name'],
    safeSite(m['url']).toString(),
    List<String>.from(m['phrases']),
    m['reply'],
    SiteRoute.values.byName(m['route']),
    m['enabled'],
  );
}

class ExecutorDevice {
  const ExecutorDevice(
    this.id,
    this.name,
    this.type,
    this.online,
    this.actions,
  );
  final String id, name, type;
  final bool online;
  final Set<ActionKind> actions;
}

/// SITE_API.md. Registry changes and execution envelopes use separate paths.
abstract interface class SiteApi {
  Future<List<Map<String, dynamic>>> sync(CloudSession session);
  Future<Map<String, dynamic>> put(
    CloudSession session,
    SiteCard card,
    String device, {
    int? revision,
  });
  Future<void> delete(CloudSession session, String siteId, int revision);
  Future<List<ExecutorDevice>> devices(CloudSession session);
  Future<void> register(CloudSession session, ExecutorDevice phone);
  Future<SiteResult> submit(
    CloudSession session,
    SiteJob job,
    bool Function() current,
  );
  Future<SiteResult?> result(CloudSession session, SiteJob job);
  Future<void> cancel(CloudSession session, SiteJob job);
  Future<List<Map<String, dynamic>>> history(CloudSession session);
}

class SiteJob {
  SiteJob(this.op, this.binding, this.expiresAt);
  final String op;
  final SiteBinding binding;
  final int expiresAt;
  Map<String, Object> envelope({bool cancel = false}) => {
    'v': 1,
    'type': cancel ? 'cancel' : 'open_site',
    'op': op,
    'siteId': binding.site,
    'deviceId': binding.device,
    'expiresAt': expiresAt,
  };
}

class SiteRegistry extends ChangeNotifier {
  SiteRegistry(
    this.scope, {
    this.api,
    this.session,
    this.openBrowser = external,
    this.foreground = active,
  });
  final String scope;
  final CloudSession? session;
  final SiteApi? api;
  final Future<bool> Function(Uri) openBrowser;
  final bool Function() foreground;
  static bool active() =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  static Future<bool> external(Uri url) =>
      launchUrl(url, mode: LaunchMode.externalApplication);
  static const _storage = MethodChannel('esp32toy/owner_keys');
  String _device = siteId();
  ExecutorDevice get phone => ExecutorDevice(
    _device,
    'Этот телефон',
    defaultTargetPlatform == TargetPlatform.iOS ? 'iOS' : 'Android',
    foreground(),
    {ActionKind.openSite},
  );
  List<SiteCard> cards = [];
  List<Map<String, dynamic>> history = [];
  bool ready = false, revoked = false, confirm = false, saving = false;
  int revision = 0;
  String? error;
  String get _key => 'sites:$scope';
  Future<void> _write(String id, Object obj) =>
      _storage.invokeMethod<void>('write', {'id': id, 'key': jsonEncode(obj)});
  Future<String?> _read(String id) =>
      _storage.invokeMethod<String>('read', {'id': id});
  Future<void> load() async {
    try {
      final raw = await _read(_key);
      if (raw != null) {
        final m = jsonDecode(raw) as Map;
        _device = m['device'];
        confirm = m['confirm'];
        cards = [for (final entry in m['cards']) SiteCard.read(entry)];
      }
      final log = await _read('log:$_key');
      if (log != null) {
        history = List<Map<String, dynamic>>.from(jsonDecode(log));
      }
      ready = true;
    } catch (_) {
      error = 'Не удалось прочитать защищённое хранилище.';
    }
    if (!revoked) notifyListeners();
  }

  void revoke() {
    revoked = true;
  }

  SiteBinding binding(SiteCard c) => (
    device: _device,
    site: c.id,
    route: c.route,
  );
  List<SiteBinding> get entries => [
    for (final c in cards)
      if (c.enabled) binding(c),
  ];
  Future<bool> save(List<SiteCard> next, {bool? parental}) async {
    if (!ready || revoked || saving) return false;
    if (next.where((c) => c.enabled).length > 32) {
      error = 'Можно включить до 32 команд сайтов.';
      notifyListeners();
      return false;
    }
    saving = true;
    try {
      for (final c in next) {
        safeSite(c.url);
      }
      await _write(_key, {
        'device': _device,
        'confirm': parental ?? confirm,
        'cards': next,
      });
      if (revoked) return false;
      cards = next;
      confirm = parental ?? confirm;
      revision++;
      error = null;
      return true;
    } catch (_) {
      error = 'Не удалось сохранить команды.';
      return false;
    } finally {
      saving = false;
      if (!revoked) notifyListeners();
    }
  }

  bool permits(SiteCard c) =>
      !revoked && ready && !saving && cards.contains(c) && c.enabled;
  Future<void> record(SiteCard c, String outcome) async {
    final row = {
      'time': DateTime.now().toIso8601String(),
      'name': c.name,
      'result': outcome,
    };
    history = [row, ...history.take(49)];
    if (!revoked) notifyListeners();
    await _write('log:$_key', history);
  }

  // Serialize read/reserve/dispatch across local and cloud paths.
  static Future<void> _tail = Future.value();
  Future<SiteResult> execute(
    SiteBinding b,
    String op,
    String path,
    bool Function() current,
  ) {
    final pending = _tail.then((_) => _execute(b, op, path, current));
    _tail = pending.then<void>((_) {}, onError: (Object _) {});
    return pending;
  }

  Future<SiteResult> _execute(
    SiteBinding b,
    String op,
    String path,
    bool Function() current,
  ) async {
    final c = cards.where((e) => binding(e) == b).firstOrNull;
    if (c == null ||
        !permits(c) ||
        !current() ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(op)) {
      return SiteResult.denied;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final key = 'ops:$_key';
    final saved = await _read(key);
    final ops =
        saved == null
            ? <String, dynamic>{}
            : jsonDecode(saved) as Map<String, dynamic>;
    ops.removeWhere((_, entry) => now - entry['time'] > 86400000);
    final prior = ops[op];
    if (prior != null) {
      if (prior['site'] != b.site || prior['device'] != b.device) {
        return SiteResult.denied;
      }
      if (!(prior['path'] == 'local' &&
          path == 'cloud' &&
          b.route == SiteRoute.hybrid &&
          prior['result'] == 'unavailable')) {
        return SiteResult.values.byName(prior['result']);
      }
    }
    if (path == 'cloud' && b.route == SiteRoute.hybrid && prior == null ||
        path == 'cloud' && b.route == SiteRoute.local ||
        path == 'local' && b.route == SiteRoute.cloud ||
        !['local', 'cloud'].contains(path)) {
      return SiteResult.denied;
    }
    Future<void> persist(SiteResult result) async {
      ops[op] = {
        'time': now,
        'device': b.device,
        'site': b.site,
        'path': path,
        'result': result.name,
      };
      await _write(key, ops);
    }

    await persist(SiteResult.unknown);
    if (!current() || !permits(c)) return SiteResult.denied;
    SiteResult result;
    try {
      if (path == 'cloud') {
        final client = api, user = session;
        if (client == null || user == null) {
          result = SiteResult.unavailable;
        } else {
          final job = SiteJob(op, b, now ~/ 1000 + 15);
          result = await client
              .submit(user, job, current)
              .timeout(const Duration(seconds: 16));
        }
      } else if (!foreground()) {
        result = SiteResult.unavailable;
      } else {
        result =
            await openBrowser(
                  safeSite(c.url),
                ).timeout(const Duration(seconds: 5))
                ? SiteResult.ok
                : SiteResult.unknown;
      }
    } catch (_) {
      result = SiteResult.unknown;
    }
    await persist(result);
    await record(c, switch (result) {
      SiteResult.ok => 'Передано браузеру',
      SiteResult.unknown => 'Результат неизвестен',
      SiteResult.denied => 'Отклонено',
      SiteResult.unavailable =>
        path == 'cloud' ? 'Облако недоступно' : 'Телефон не на переднем плане',
    });
    return result;
  }
}
