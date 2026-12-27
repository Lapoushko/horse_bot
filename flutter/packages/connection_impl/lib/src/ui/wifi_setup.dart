import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'owner_tcp.dart' show hexBytes, unhex;

typedef AccessPoint = ({String hex, int signal, bool supported});

class WifiSetup extends ChangeNotifier {
  WifiSetup(this._send);
  final Future<bool> Function(String) _send;
  Completer<String>? _pending;
  bool disconnected = false, _cancel = false;
  String? task, error;
  String state = 'offline', internet = 'unknown', result = 'idle';
  int count = 0, active = -1;
  List<String> saved = [];
  List<AccessPoint> found = [];
  String? get current =>
      active >= 0 && active < saved.length ? saved[active] : null;
  bool get busy => task != null;

  static String ssid(String name) {
    final bytes = utf8.encode(name);
    if (bytes.isEmpty || bytes.length > 32 || bytes.contains(0)) {
      throw const FormatException(
        'Имя сети должно занимать от 1 до 32 байт UTF-8.',
      );
    }
    return hexBytes(bytes);
  }

  static String password(String value) {
    if (!RegExp(r'^(?:[ -~]{8,63}|[A-Fa-f0-9]{64})$').hasMatch(value)) {
      throw const FormatException(
        'Введите 8–63 печатных символа ASCII или 64 шестнадцатеричных символа.',
      );
    }
    return hexBytes(ascii.encode(value));
  }

  static String valid(String hex) {
    if (!RegExp(r'^(?:[a-fA-F0-9]{2}){1,32}$').hasMatch(hex) ||
        unhex(hex).contains(0)) {
      throw const FormatException('Неверное имя сети от игрушки.');
    }
    return hex;
  }

  static String label(String hex) => utf8
      .decode(unhex(valid(hex)), allowMalformed: true)
      .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '�');

  void receive(String line) {
    final p = _pending;
    if (p != null && !p.isCompleted && line.startsWith('NET ')) {
      p.complete(line);
    }
  }

  void close() {
    if (disconnected) return;
    disconnected = true;
    receive('NET ERR disconnected');
    scheduleMicrotask(notifyListeners);
  }

  static const messages = {
    'auth': 'Подключитесь по Bluetooth заново для авторизации.',
    'busy':
        'Игрушка занята. Дождитесь окончания записи, воспроизведения или поиска.',
    'format': 'Проверьте имя сети и пароль.',
    'index': 'Список изменился. Обновите его.',
    'unknown': 'Сеть не найдена в памяти игрушки.',
    'full': 'Сохранено пять сетей. Удалите одну из них.',
    'storage': 'Игрушка не смогла сохранить сеть.',
    'scan': 'Не удалось найти сети. Повторите поиск.',
    'offline': 'Игрушка не подключена к Wi-Fi.',
    'unavailable': 'Проверка пока недоступна. Дождитесь синхронизации времени.',
    'command': 'Прошивка не поддерживает команду.',
    'timeout':
        'Игрушка не подключилась за 20 секунд. Проверьте сигнал и пароль.',
    'cancelled': 'Подключение отменено.',
    'disconnected':
        'Связь потеряна. Подключитесь по Bluetooth и обновите список.',
  };
  Future<String> _ask(String command) async {
    if (disconnected || _pending != null) {
      throw FormatException(messages['disconnected']!);
    }
    final pending = _pending = Completer<String>();
    try {
      if (!await _send('NET $command')) {
        close();
      }
      final line = await pending.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          close();
          return 'NET ERR disconnected';
        },
      );
      if (line.startsWith('NET ERR ')) {
        final code = line.substring(8);
        if (code == 'auth') close();
        throw FormatException(messages[code] ?? 'Ошибка настройки сети.');
      }
      return line;
    } finally {
      _pending = null;
    }
  }

  void _require(bool ok) {
    if (!ok) {
      throw const FormatException('Неожиданный ответ Wi-Fi. Обновите список.');
    }
  }

  Future<void> _status() async {
    final m = RegExp(
      r'^NET STATUS (online|offline|joining|scanning) count=([0-5]) active=(-1|[0-4]) result=(\w+) ip=\S+ internet=(\w+)$',
    ).firstMatch(await _ask('STATUS'));
    _require(m != null);
    state = m![1]!;
    count = int.parse(m[2]!);
    active = int.parse(m[3]!);
    result = m[4]!;
    internet = m[5]!;
    _require(active < count);
  }

  Future<void> _load() async {
    await _status();
    final list = <String>[];
    for (var i = 0; i < count; i++) {
      final line = await _ask('SAVED $i');
      _require(line.startsWith('NET SAVED $i '));
      list.add(valid(line.split(' ').last));
    }
    saved = list;
  }

  Future<bool> _run(
    String title,
    Future<void> Function() body, {
    bool mutation = false,
  }) async {
    if (busy || disconnected) return false;
    task = title;
    error = null;
    _cancel = false;
    notifyListeners();
    try {
      await body();
      return !disconnected;
    } catch (e) {
      error = e is FormatException ? e.message : 'Ошибка связи с игрушкой.';
      if (mutation && !disconnected) {
        try {
          await _load();
        } catch (_) {}
      }
      return false;
    } finally {
      task = null;
      notifyListeners();
    }
  }

  Future<bool> refresh() => _run('Обновление', _load);
  static Future<void> _tick() =>
      Future<void>.delayed(const Duration(milliseconds: 500));
  Future<bool> scan() => _run('Поиск сетей', () async {
    found = [];
    _require(await _ask('SCAN') == 'NET SCANNING');
    final clock = Stopwatch()..start();
    while (clock.elapsedMilliseconds < 12000) {
      await _tick();
      final line = await _ask('COUNT');
      if (line == 'NET SCANNING') continue;
      _require(line.startsWith('NET COUNT '));
      final n = int.parse(line.split(' ').last);
      _require(n >= 0 && n <= 32);
      final list = <AccessPoint>[];
      for (var i = 0; i < n; i++) {
        final f = (await _ask('AP $i')).split(' ');
        _require(f.length == 6 && f[1] == 'AP' && f[2] == '$i');
        list.add((
          hex: f[5] == '-' ? '-' : valid(f[5]),
          signal: int.parse(f[3]),
          supported: f[4] == 'psk',
        ));
      }
      found = list..sort((a, b) => b.signal.compareTo(a.signal));
      if (list.isEmpty) error = 'Сети не найдены. Можно ввести имя вручную.';
      return;
    }
    throw const FormatException('Поиск занял больше 12 секунд.');
  });
  void cancel() {
    _cancel = true;
  }

  Future<bool> connect(String hex, {String? pass}) =>
      _run('Подключение', () async {
        valid(hex);
        final cmd = pass == null ? 'USE $hex' : 'JOIN $hex ${password(pass)}';
        _require(await _ask(cmd) == 'NET JOINING');
        final watch = Stopwatch()..start();
        while (watch.elapsedMilliseconds < 24000) {
          await _tick();
          await _status();
          if (result != 'pending') {
            await _load();
            if (result != 'saved' ||
                state != 'online' ||
                current?.toLowerCase() != hex.toLowerCase()) {
              throw FormatException(
                messages[result] ??
                    'Подключение к выбранной сети не подтверждено.',
              );
            }
            return;
          }
          if (_cancel) {
            _require(await _ask('CANCEL') == 'NET CANCELLED');
            throw FormatException(messages['cancelled']!);
          }
        }
        throw const FormatException(
          'Нет подтверждения подключения. Обновите список.',
        );
      }, mutation: true);
  Future<bool> forget(String hex) => _run('Удаление', () async {
    _require(await _ask('FORGET ${valid(hex)}') == 'NET FORGOT');
    await _load();
  }, mutation: true);
  Future<bool> reset() => _run('Сброс Wi-Fi', () async {
    _require(await _ask('RESET CONFIRM') == 'NET RESET OK');
    await _load();
  }, mutation: true);
  Future<bool> check() => _run('Проверка интернета', () async {
    _require(await _ask('CHECK') == 'NET CHECKING');
    for (var i = 0; i < 40; i++) {
      await _tick();
      await _status();
      if (internet == 'ok' || internet == 'failed') return;
    }
    throw const FormatException('Нет результата проверки. Повторите позже.');
  });
}
