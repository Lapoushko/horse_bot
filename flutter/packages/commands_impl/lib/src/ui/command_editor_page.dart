import 'package:flutter/material.dart';

import 'package:commands_api/commands_api.dart';

import 'command_editor_view_model.dart';

class CommandEditorPage extends StatefulWidget {
  const CommandEditorPage({
    super.key,
    this.command,
    this.existingCommands = const [],
    this.onSave,
  });

  final ToyCommand? command;
  final List<ToyCommand> existingCommands;
  final Future<bool> Function(ToyCommand)? onSave;

  @override
  State<CommandEditorPage> createState() => _CommandEditorPageState();
}

class _CommandEditorPageState extends State<CommandEditorPage> {
  final _formKey = GlobalKey<FormState>();
  final _phraseKey = GlobalKey<FormFieldState<String>>();
  late final TextEditingController _phrase;
  late final CommandEditorViewModel _viewModel;

  @override
  void initState() {
    super.initState();
    _phrase = TextEditingController(text: widget.command?.phrase);
    _viewModel = CommandEditorViewModel(
      command: widget.command,
      existingCommands: widget.existingCommands,
      onSave: widget.onSave,
    );
  }

  @override
  void dispose() {
    _phrase.dispose();
    _viewModel.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_viewModel.isSaving) return;
    FocusManager.instance.primaryFocus?.unfocus();
    _viewModel.beginValidation();
    final phraseIsValid = _formKey.currentState!.validate();
    final emptyStep = _viewModel.firstEmptyStep;
    if (!phraseIsValid || emptyStep != -1) {
      final GlobalKey key =
          phraseIsValid
              ? GlobalObjectKey(_viewModel.steps[emptyStep])
              : _phraseKey;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final field = key.currentContext;
        if (field != null) {
          Scrollable.ensureVisible(
            field,
            alignment: 0.1,
            duration: const Duration(milliseconds: 220),
          );
        }
      });
      return;
    }

    try {
      final command = await _viewModel.save(_phrase.text);
      if (mounted && command != null) Navigator.of(context).pop(command);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Не удалось сохранить команду')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _viewModel,
    builder: (context, _) => _buildEditor(context),
  );

  Widget _buildEditor(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.command == null ? 'Новая команда' : 'Изменить команду',
        ),
      ),
      body: SafeArea(
        top: false,
        child: Form(
          key: _formKey,
          canPop: !_viewModel.isSaving,
          child: SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextFormField(
                      key: _phraseKey,
                      controller: _phrase,
                      textCapitalization: TextCapitalization.sentences,
                      maxLength: ToyCommand.maxPhraseLength,
                      enabled: !_viewModel.isSaving,
                      autovalidateMode:
                          _viewModel.attemptedSave
                              ? AutovalidateMode.onUserInteraction
                              : AutovalidateMode.disabled,
                      validator: _viewModel.validatePhrase,
                      decoration: const InputDecoration(
                        labelText: 'Фраза для запуска',
                        hintText: 'Например, «Световой танец»',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text('Цепочка действий', style: theme.textTheme.titleLarge),
                    const SizedBox(height: 4),
                    Text(
                      'Действия шага запускаются вместе. Следующий шаг '
                      'ждёт, пока завершатся все действия текущего.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 16),
                    for (final (index, step) in _viewModel.steps.indexed) ...[
                      if (index > 0)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Icon(
                            Icons.arrow_downward_rounded,
                            color: theme.colorScheme.outline,
                            size: 20,
                          ),
                        ),
                      _StepCard(
                        key: GlobalObjectKey(step),
                        number: index + 1,
                        actions: step.actions,
                        showError:
                            _viewModel.attemptedSave && step.actions.isEmpty,
                        onActionChanged:
                            _viewModel.isSaving
                                ? null
                                : (action, selected) => _viewModel.toggleAction(
                                  step,
                                  action,
                                  selected,
                                ),
                        onMoveUp:
                            _viewModel.isSaving || index == 0
                                ? null
                                : () => _viewModel.moveStep(step, -1),
                        onMoveDown:
                            _viewModel.isSaving ||
                                    index == _viewModel.steps.length - 1
                                ? null
                                : () => _viewModel.moveStep(step, 1),
                        onRemove:
                            _viewModel.isSaving || _viewModel.steps.length == 1
                                ? null
                                : () => _viewModel.removeStep(step),
                      ),
                    ],
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed:
                          _viewModel.isSaving ? null : _viewModel.addStep,
                      icon: const Icon(Icons.add),
                      label: const Text('Добавить шаг'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(20, 8, 20, 12),
        child: Align(
          alignment: Alignment.center,
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 620),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _viewModel.isSaving ? null : _save,
                child: Text(
                  _viewModel.isSaving ? 'Сохранение…' : 'Сохранить команду',
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StepCard extends StatelessWidget {
  const _StepCard({
    super.key,
    required this.number,
    required this.actions,
    required this.showError,
    required this.onActionChanged,
    required this.onMoveUp,
    required this.onMoveDown,
    required this.onRemove,
  });

  final int number;
  final Set<ToyAction> actions;
  final bool showError;
  final void Function(ToyAction, bool)? onActionChanged;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card.filled(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 4, 10, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    'Шаг $number',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Переместить шаг $number вверх',
                      onPressed: onMoveUp,
                      icon: const Icon(Icons.arrow_upward_rounded),
                    ),
                    IconButton(
                      tooltip: 'Переместить шаг $number вниз',
                      onPressed: onMoveDown,
                      icon: const Icon(Icons.arrow_downward_rounded),
                    ),
                    IconButton(
                      tooltip: 'Удалить шаг $number',
                      onPressed: onRemove,
                      icon: const Icon(Icons.delete_outline_rounded),
                    ),
                  ],
                ),
              ],
            ),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final action in ToyAction.values)
                  FilterChip(
                    label: Text(action.label),
                    selected: actions.contains(action),
                    onSelected:
                        onActionChanged == null
                            ? null
                            : (selected) => onActionChanged!(action, selected),
                  ),
              ],
            ),
            if (showError)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'Выберите хотя бы одно действие',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
