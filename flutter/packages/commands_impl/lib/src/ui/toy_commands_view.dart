import 'package:commands_api/commands_api.dart';
import 'package:flutter/material.dart';

import 'command_editor_page.dart';

class ToyCommandsView extends StatelessWidget {
  const ToyCommandsView({
    super.key,
    required this.commands,
    this.onSave,
    this.onDelete,
    this.onRun,
    this.canRun = false,
  });

  final List<ToyCommand> commands;
  final Future<bool> Function(ToyCommand)? onDelete;

  Future<void> _delete(BuildContext context, ToyCommand command) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: Text('Удалить «${command.phrase}»?'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Удалить'),
              ),
            ],
          ),
    );
    if (confirmed == true && context.mounted) await onDelete?.call(command);
  }

  final ValueChanged<ToyCommand>? onRun;
  final bool canRun;
  final Future<bool> Function(ToyCommand? original, ToyCommand command)? onSave;

  void _edit(BuildContext context, [ToyCommand? original]) {
    final save = onSave;
    if (save == null) return;
    Navigator.of(context).push<ToyCommand>(
      MaterialPageRoute(
        builder:
            (context) => CommandEditorPage(
              command: original,
              existingCommands: commands,
              onSave: (command) => save(original, command),
            ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      FilledButton.icon(
        onPressed: onSave == null ? null : () => _edit(context),
        icon: const Icon(Icons.add),
        label: const Text('Новая команда'),
      ),
      const SizedBox(height: 12),
      if (commands.isEmpty) const Text('Команд пока нет.'),
      for (final command in commands) ...[
        _CommandCard(
          command: command,
          onDelete: onDelete == null ? null : () => _delete(context, command),
          onEdit: onSave == null ? null : () => _edit(context, command),
          showRun: onRun != null,
          onRun: canRun ? () => onRun?.call(command) : null,
        ),
        const SizedBox(height: 12),
      ],
    ],
  );
}

class _CommandCard extends StatelessWidget {
  const _CommandCard({
    required this.command,
    required this.showRun,
    this.onDelete,
    this.onEdit,
    this.onRun,
  });

  final VoidCallback? onDelete;
  final bool showRun;
  final VoidCallback? onRun;
  final ToyCommand command;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    command.phrase,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                IconButton(
                  tooltip: 'Редактировать команду',
                  onPressed: onEdit,
                  icon: const Icon(Icons.edit_outlined),
                ),
                IconButton(
                  tooltip: 'Удалить команду',
                  onPressed: onDelete,
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
            for (final (index, step) in command.steps.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  'Шаг ${index + 1} · ${step.map((action) => action.label).join(' + ')}',
                ),
              ),
            if (showRun)
              FilledButton.tonalIcon(
                onPressed: onRun,
                icon: const Icon(Icons.send_rounded),
                label: const Text('Запустить на ESP32'),
              ),
          ],
        ),
      ),
    );
  }
}
