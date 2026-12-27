import 'package:connection_api/connection_api.dart';
import 'package:flutter/material.dart';

import 'ble_connection_view_model.dart';

class BleConnectionPanel extends StatelessWidget {
  const BleConnectionPanel({
    super.key,
    required this.viewModel,
    this.remembered,
    this.onConnect,
  });

  final BleConnectionViewModel viewModel;
  final ToyBleDevice? remembered;
  final ValueChanged<ToyBleDevice>? onConnect;

  Widget _deviceTile(ToyBleDevice device, {required bool saved}) => ListTile(
    contentPadding: EdgeInsets.zero,
    title: Text(device.name.isEmpty ? 'Игрушка ESP32' : device.name),
    subtitle: saved ? const Text('Привязана к профилю') : null,
    trailing: TextButton(
      onPressed: onConnect == null ? null : () => onConnect!(device),
      child: const Text('Подключить'),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: viewModel,
    builder: (context, _) {
      final device = viewModel.device;
      final error = viewModel.error;

      return Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (device != null) ...[
                Text(device.name.isEmpty ? 'Игрушка ESP32' : device.name),
                Text(
                  viewModel.hasBoard ? 'На связи по Bluetooth' : 'Подключение…',
                ),
                OutlinedButton(
                  onPressed: viewModel.disconnect,
                  child: const Text('Отключить'),
                ),
              ] else ...[
                if (remembered case final saved?)
                  _deviceTile(saved, saved: true),
                FilledButton.tonal(
                  onPressed: viewModel.isScanning ? null : viewModel.startScan,
                  child: Text(
                    viewModel.isScanning
                        ? 'Ищу игрушку…'
                        : remembered == null
                        ? 'Найти игрушку'
                        : 'Найти другую игрушку',
                  ),
                ),
                for (final found in viewModel.devices)
                  if (found.id != remembered?.id)
                    _deviceTile(found, saved: false),
              ],
              if (error != null)
                Text(
                  error,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      );
    },
  );
}
