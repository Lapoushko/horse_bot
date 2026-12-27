import 'dart:collection';

import 'package:commands_api/commands_api.dart';
import 'package:flutter/foundation.dart';

class DraftStep {
  DraftStep(Iterable<ToyAction> actions) : _actions = actions.toSet();

  final Set<ToyAction> _actions;

  Set<ToyAction> get actions => UnmodifiableSetView(_actions);
}

class CommandEditorViewModel extends ChangeNotifier {
  CommandEditorViewModel({
    required ToyCommand? command,
    required List<ToyCommand> existingCommands,
    required Future<bool> Function(ToyCommand)? onSave,
  }) : _onSave = onSave,
       _existingPhrases = {
         for (final existing in existingCommands)
           if (existing != command) normalizePhrase(existing.phrase),
       },
       _steps = [
         for (final step in command?.steps ?? const [<ToyAction>[]])
           DraftStep(step),
       ];

  final Future<bool> Function(ToyCommand)? _onSave;
  final Set<String> _existingPhrases;
  final List<DraftStep> _steps;
  bool _attemptedSave = false;
  bool _isSaving = false;
  bool _disposed = false;

  List<DraftStep> get steps => UnmodifiableListView(_steps);
  bool get attemptedSave => _attemptedSave;
  bool get isSaving => _isSaving;
  int get firstEmptyStep => _steps.indexWhere((step) => step.actions.isEmpty);

  String? validatePhrase(String? value) {
    final phrase = (value ?? '').trim();
    final key = normalizePhrase(phrase);
    if (key.isEmpty) return 'Введите фразу с буквами или цифрами';
    if (phrase.runes.length > ToyCommand.maxPhraseLength) {
      return 'Сократите фразу до ${ToyCommand.maxPhraseLength} символов';
    }
    if (_existingPhrases.contains(key)) {
      return 'У этого профиля уже есть такая фраза';
    }
    return null;
  }

  void beginValidation() {
    _attemptedSave = true;
    notifyListeners();
  }

  Future<ToyCommand?> save(String phrase) async {
    if (_isSaving || validatePhrase(phrase) != null || firstEmptyStep != -1) {
      return null;
    }
    final command = ToyCommand(
      phrase: phrase.trim(),
      steps: [for (final step in _steps) step.actions.toList()],
    );
    final onSave = _onSave;
    if (onSave == null) return command;

    _isSaving = true;
    notifyListeners();
    try {
      return await onSave(command) ? command : null;
    } finally {
      _isSaving = false;
      if (!_disposed) notifyListeners();
    }
  }

  void addStep() {
    if (_isSaving) return;
    _steps.add(DraftStep(const []));
    notifyListeners();
  }

  void moveStep(DraftStep step, int offset) {
    if (_isSaving) return;
    final from = _steps.indexOf(step);
    final to = from + offset;
    if (from < 0 || to < 0 || to >= _steps.length) return;
    _steps.removeAt(from);
    _steps.insert(to, step);
    notifyListeners();
  }

  void removeStep(DraftStep step) {
    if (_isSaving || _steps.length <= 1) return;
    if (_steps.remove(step)) notifyListeners();
  }

  void toggleAction(DraftStep step, ToyAction action, bool selected) {
    if (_isSaving || !_steps.contains(step)) return;
    final changed =
        selected ? step._actions.add(action) : step._actions.remove(action);
    if (changed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
