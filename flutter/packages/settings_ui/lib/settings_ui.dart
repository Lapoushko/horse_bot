import 'package:flutter/material.dart';

class SettingsChoice<T> extends StatelessWidget {
  const SettingsChoice({
    super.key,
    required this.icon,
    required this.title,
    required this.value,
    required this.options,
    required this.label,
    this.description,
    this.onChanged,
  });

  final IconData icon;
  final String title;
  final T? value;
  final List<T> options;
  final String Function(T) label;
  final String? description;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: theme.colorScheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CircleAvatar(
              backgroundColor: theme.colorScheme.primaryContainer,
              foregroundColor: theme.colorScheme.onPrimaryContainer,
              child: Icon(icon),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: theme.textTheme.labelLarge),
                  Semantics(
                    label: title,
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<T>(
                        key: ValueKey(title),
                        value: value,
                        hint: const Text('Выбрать'),
                        isExpanded: true,
                        onChanged:
                            onChanged == null
                                ? null
                                : (next) {
                                  if (next != null && next != value) {
                                    onChanged!(next);
                                  }
                                },
                        items: [
                          for (final option in options)
                            DropdownMenuItem(
                              value: option,
                              child: Text(
                                label(option),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (description != null)
                    Text(
                      description!,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
