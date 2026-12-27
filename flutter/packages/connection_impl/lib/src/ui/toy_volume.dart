import 'dart:async';
import 'package:flutter/foundation.dart';

/// One instance per authenticated connection. No volume is persisted here.
class ToyVolume extends ChangeNotifier {
  ToyVolume(this._send);
  final Future<bool> Function(String) _send;
  int? value, _confirmed, _previous, _queued;
  int? get restoreLevel => _previous;
  bool enabled = false, _closed = false, _inFlight = false, _superseded = false;
  Timer? _cooldown, _deadline;
  String? error;

  void start() {
    enabled = true;
    refresh();
  }

  void refresh() {
    if (enabled && !_closed && !_inFlight) _issue('AUDIO STATUS');
  }

  void change(int level) {
    if (!enabled || _closed || value == null || level < 0 || level > 100) {
      return;
    }
    if (level == 0 && value! > 0) _previous = value;
    value = level;
    error = null;
    _queued = level;
    notifyListeners();
    _pump();
  }

  void mute() => change(0);
  void restore() {
    if (_previous != null) change(_previous!);
  }

  void _pump() {
    if (_closed || _inFlight || _cooldown != null || _queued == null) return;
    final level = _queued;
    _queued = null;
    if (level == _confirmed) return;
    _cooldown = Timer(const Duration(milliseconds: 150), () {
      _cooldown = null;
      _pump();
    });
    _issue('AUDIO VOLUME $level');
  }

  void _issue(String command) {
    _inFlight = true;
    _superseded = false;
    final deadline =
        _deadline = Timer(const Duration(seconds: 3), () {
          _finish(null, 'ESP32 не подтвердила громкость.');
        });
    unawaited(
      Future.sync(() => _send(command)).catchError((Object _) => false).then((
        ok,
      ) {
        if (!ok && !_closed && identical(_deadline, deadline) && _inFlight) {
          _finish(null, 'Не удалось передать громкость игрушке.');
        }
      }),
    );
  }

  static final _event = RegExp(r'^VOL CHANGED (\d{1,3})$');
  static final _field = RegExp(r'(?:^|\s)volume=(\d{1,3})(?:\s|$)');
  bool receive(String line) {
    if (!enabled || _closed) return false;
    if (line.startsWith('VOL CHANGED ')) {
      final level = int.tryParse(_event.firstMatch(line)?[1] ?? '');
      if (level != null && level <= 100) {
        _superseded = _inFlight;
        _queued = null;
        _apply(level);
        error = null;
        notifyListeners();
      }
      return true;
    }
    if (line == 'AUDIO ERR volume') {
      if (_inFlight) _finish(null, 'Допустимая громкость от 0 до 100%.');
      return true;
    }
    if (!line.startsWith('AUDIO ')) return false;
    final field = _field.firstMatch(line);
    if (field == null) return false;
    final level = int.parse(field[1]!);
    if (_inFlight) {
      if (level > 100) {
        _finish(null, 'Некорректная громкость ESP32.');
      } else {
        _finish(level, null);
      }
    } else if (level <= 100 && _queued == null) {
      _apply(level);
      notifyListeners();
    }
    return true;
  }

  void _apply(int level) {
    if (level > 0) _previous = level;
    _confirmed = level;
    if (_queued == null) value = level;
  }

  void _finish(int? level, String? problem) {
    _deadline?.cancel();
    _inFlight = false;
    if (!_superseded) {
      error = problem;
      if (level != null) {
        _apply(level);
      } else if (_queued == null) {
        value = _confirmed;
      }
    }
    notifyListeners();
    _pump();
  }

  @override
  void dispose() {
    _closed = true;
    _deadline?.cancel();
    _cooldown?.cancel();
    super.dispose();
  }
}
