import 'dart:async';

enum SiteRoute { local, cloud, hybrid }

enum SiteResult { ok, denied, unavailable, unknown }

typedef SiteBinding = ({String device, String site, SiteRoute route});
typedef SiteDispatch =
    Future<SiteResult> Function(
      SiteBinding binding,
      String op,
      String path,
      bool Function() current,
    );

/// Lives for a single authorized PROTO 2 session. Never holds URLs.
class SiteSession {
  SiteSession(this.send);
  final Future<bool> Function(String) send;
  final _slots = <SiteBinding>[];
  bool registering = false;
  int _epoch = 0;
  int? _slot;
  String? _op, _path;
  SiteDispatch? _dispatch;
  SiteResult? _last;
  bool _waiting = false;
  Completer<bool>? _ack;
  String? _expected;
  final _token = RegExp(r'^[A-Za-z0-9_-]{1,24}$');
  int? slot(SiteBinding b) {
    final i = _slots.indexOf(b);
    return i < 0 ? null : i + 1;
  }

  void cancel() {
    _epoch++;
    _slot = null;
    _dispatch = null;
    _op = null;
    _path = null;
    _last = null;
    _waiting = false;
  }

  void close() {
    cancel();
    _slots.clear();
    if (_ack?.isCompleted == false) _ack!.complete(false);
  }

  Future<void> register(List<SiteBinding> entries, bool Function() idle) async {
    if (entries.length > 32 ||
        entries.any(
          (b) => !_token.hasMatch(b.device) || !_token.hasMatch(b.site),
        )) {
      throw const FormatException('Проверьте список назначений.');
    }
    if (registering || !idle()) {
      throw const FormatException('Дождитесь окончания диалога.');
    }
    registering = true;
    _slots.clear();
    Future<void> write(String line, String expected) async {
      if (!idle()) {
        throw const FormatException('Регистрация прервана диалогом.');
      }
      _expected = expected;
      final ack = _ack = Completer<bool>();
      if (!await send(line) ||
          !await ack.future.timeout(
            const Duration(seconds: 3),
            onTimeout: () => false,
          )) {
        throw const FormatException('Игрушка не подтвердила список сайтов.');
      }
    }

    try {
      await write('SITE CLEAR', 'SITE CLEAR OK');
      for (var i = 0; i < entries.length; i++) {
        final b = entries[i];
        await write(
          'SITE SET ${i + 1} ${b.device} ${b.site} ${b.route.name}',
          'SITE SET ${i + 1} OK',
        );
      }
      if (idle()) _slots.addAll(entries);
    } finally {
      _ack = null;
      registering = false;
    }
  }

  void arm(int index, SiteDispatch dispatch) {
    cancel();
    if (index < 1 || index > _slots.length || registering) {
      throw const FormatException('Сайт не зарегистрирован.');
    }
    _slot = index;
    _dispatch = dispatch;
  }

  static final _event = RegExp(
    r'^SITE (OPEN|CANCEL) ([0-9a-f]{32}) (local|cloud) ([1-9]|[12][0-9]|3[0-2]) ([a-zA-Z0-9_-]{1,24}) ([a-zA-Z0-9_-]{1,24})$',
  );
  void receive(String line) {
    if (line == 'SITE ERR stale') return;
    if (_ack?.isCompleted == false &&
        (line == _expected || line.startsWith('SITE ERR '))) {
      _ack!.complete(line == _expected);
      return;
    }
    final m = _event.firstMatch(line);
    if (m == null || _slot == null) return;
    final op = m[2]!, path = m[3]!, b = _slots[_slot! - 1];
    final match =
        int.parse(m[4]!) == _slot && m[5] == b.device && m[6] == b.site;
    if (m[1] == 'CANCEL') {
      if (match && _op == op && _path == path) cancel();
      return;
    }
    if (_op != null && _op != op) return;
    final fallback =
        b.route == SiteRoute.hybrid &&
        _path == 'local' &&
        path == 'cloud' &&
        _last == SiteResult.unavailable;
    if (!match ||
        (_op == null &&
            path != (b.route == SiteRoute.cloud ? 'cloud' : 'local'))) {
      unawaited(send('SITE RESULT $op $path DENIED'));
      return;
    }
    if (_waiting) return;
    if (_op != null && !fallback) {
      if (_path == path && _last != null) {
        unawaited(send('SITE RESULT $op $path ${_last!.name.toUpperCase()}'));
      }
      return;
    }
    _op = op;
    _path = path;
    _waiting = true;
    unawaited(_run(b, op, path, _epoch));
  }

  Future<void> _run(SiteBinding b, String op, String path, int epoch) async {
    bool current() => epoch == _epoch && _waiting && _path == path;
    SiteResult result;
    try {
      result = await _dispatch!(b, op, path, current).timeout(
        Duration(seconds: path == 'local' ? 6 : 17),
        onTimeout: () => SiteResult.unknown,
      );
    } catch (_) {
      result = SiteResult.unknown;
    }
    if (!current()) return;
    _last = result;
    _waiting = false;
    await send('SITE RESULT $op $path ${result.name.toUpperCase()}');
  }
}
