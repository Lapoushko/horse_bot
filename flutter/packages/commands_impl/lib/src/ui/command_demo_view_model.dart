import 'package:commands_api/commands_api.dart';
import 'package:flutter/foundation.dart';

import '../domain/run_toy_command.dart';

class CommandDemoViewModel extends ChangeNotifier {
  CommandDemoViewModel(this.command);

  final ToyCommand command;
  final _completedActions = <ToyAction>{};
  int _stepIndex = 0;
  bool _isComplete = false;
  bool _disposed = false;

  int get stepIndex => _stepIndex;
  bool get isComplete => _isComplete;
  bool isActionComplete(ToyAction action) => _completedActions.contains(action);

  Future<void> start() async {
    await runToyCommand(
      command,
      (action) async {
        if (_disposed) return;
        await Future<void>.delayed(action.demoDuration);
        if (_disposed) return;
        _completedActions.add(action);
        notifyListeners();
      },
      onStepStarted: (index) {
        if (_disposed) return;
        _stepIndex = index;
        _completedActions.clear();
        notifyListeners();
      },
    );
    if (_disposed) return;
    _isComplete = true;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
