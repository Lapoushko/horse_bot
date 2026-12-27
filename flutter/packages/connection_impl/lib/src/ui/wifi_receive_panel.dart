import 'package:flutter/material.dart';

import 'wifi_receive_view_model.dart';

class WifiReceivePanel extends StatelessWidget {
  const WifiReceivePanel({super.key, required this.viewModel});

  final WifiReceiveViewModel viewModel;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: viewModel,
    builder: (context, _) {
      final theme = Theme.of(context);
      final errorMessage = viewModel.errorMessage;
      return Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Wi-Fi', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              if (viewModel.isReceiving) ...[
                if (!viewModel.hasBoard) const Text('Поиск ESP32…'),
              ] else
                const Text('Подключите телефон и ESP32 к одной сети Wi-Fi.'),
              if (viewModel.hasBoard)
                const Text('ESP32 · Wi-Fi v2 · связь защищена'),
              if (viewModel.colors case final colors?) ...[
                Text(colors, style: const TextStyle(fontSize: 20)),
                const Text(
                  'Сравни все 10 цветов. Только при полном совпадении после первого цикла нажми кнопку платы.',
                ),
                TextButton(
                  onPressed: viewModel.reject,
                  child: const Text('Цвета не совпали'),
                ),
              ] else if (viewModel.connecting)
                const LinearProgressIndicator()
              else if (viewModel.foundName != null && !viewModel.hasBoard) ...[
                TextButton(
                  onPressed: () => viewModel.connect(),
                  child: const Text('Повторить вход'),
                ),
                TextButton(
                  onPressed: () => viewModel.connect(pair: true),
                  child: const Text('Привязать новую плату по Wi-Fi'),
                ),
              ],
              if (errorMessage != null)
                Text(
                  errorMessage,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              const SizedBox(height: 12),
              FilledButton.tonal(
                onPressed:
                    viewModel.isStarting
                        ? null
                        : viewModel.isReceiving
                        ? viewModel.release
                        : viewModel.start,
                child: Text(
                  viewModel.isReceiving ? 'Отключиться' : 'Подключиться',
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
