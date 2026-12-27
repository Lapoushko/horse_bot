import 'dart:async';
import 'dart:convert';
import 'dart:math';

class PlanDispatch {
  PlanDispatch(this.onChanged);

  final void Function() onChanged;
  int? _pendingId;
  Timer? _timer;
  Completer<bool>? _done;
  Future<bool> get completion => _done?.future ?? Future.value(false);
  String? status;

  bool get isRunning => _pendingId != null;

  Future<void> run(
    String name,
    List<List<String>> steps,
    FutureOr<bool> Function(String) send,
  ) async {
    if (isRunning) return;
    if (steps.isEmpty || steps.length > 16) {
      status = 'Для запуска на ESP32 нужно от 1 до 16 шагов.';
      onChanged();
      return;
    }

    final id = Random.secure().nextInt(0x7ffffffe) + 1;
    _done = Completer<bool>();
    _pendingId = id;
    status = 'Отправлено: $name. Жду ответ ESP32.';
    _timer = Timer(Duration(seconds: steps.length * 3 + 5), () {
      _finish('ESP32 не подтвердила завершение.');
      onChanged();
    });
    onChanged();

    try {
      if (await send(jsonEncode({'id': id, 'steps': steps}))) return;
    } catch (_) {
      // The transport can close while it is sending a plan.
    }
    if (_pendingId == id) {
      _finish('Не удалось отправить команду. Проверь подключение.');
      onChanged();
    }
  }

  void receive(String message) {
    final id = _pendingId;
    if (id == null) return;
    final prefix = 'PLAN $id ';
    if (!message.startsWith(prefix)) return;
    final event = message.substring(prefix.length);
    if (event == 'PLAN DONE') {
      _finish('ESP32 завершила команду.', success: true);
    } else if (event == 'ERR Busy') {
      _finish('ESP32 уже выполняет команду.');
    } else if (event.startsWith('ERR ')) {
      _finish('ESP32 отклонила команду.');
    } else if (event.startsWith('ACK steps=')) {
      status = 'ESP32 выполняет команду.';
    } else {
      return;
    }
    onChanged();
  }

  void reset() => _finish(null);

  void _finish(String? message, {bool success = false}) {
    _done?.complete(success);
    _done = null;
    _timer?.cancel();
    _timer = null;
    _pendingId = null;
    status = message;
  }
}
