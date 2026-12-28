import 'package:connection_api/connection_api.dart';
import 'package:flutter/material.dart';
import 'package:settings_ui/settings_ui.dart';

import 'src/ui/ble_connection_panel.dart';
import 'src/ui/ble_connection_view_model.dart';
import 'src/ui/wifi_receive_panel.dart';
import 'src/ui/wifi_receive_view_model.dart';

export 'src/data/udp_wifi_receiver.dart';
export 'src/ui/ble_microphone.dart';
export 'src/ui/toy_event.dart';
export 'src/ui/site_session.dart';
export 'src/ui/toy_volume.dart';
export 'src/ui/wifi_setup.dart';
export 'src/ui/ble_connection_view_model.dart';
export 'src/ui/wifi_receive_view_model.dart';

class ConnectionSettingsView extends StatelessWidget {
  const ConnectionSettingsView({
    super.key,
    required this.wifi,
    required this.ble,
    this.bluetoothDevice,
    this.onConnectBluetooth,
    this.transport,
    this.onChanged,
  });

  final WifiReceiveViewModel wifi;
  final BleConnectionViewModel ble;
  final ToyBleDevice? bluetoothDevice;
  final ValueChanged<ToyBleDevice>? onConnectBluetooth;

  final ToyTransport? transport;
  final ValueChanged<ToyTransport>? onChanged;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SettingsChoice<ToyTransport>(
        icon:
            transport == ToyTransport.wifi
                ? Icons.wifi_rounded
                : Icons.bluetooth_rounded,
        title: 'Способ подключения',
        value: transport,
        options: ToyTransport.values,
        label: (transport) => transport.label,
        onChanged: onChanged,
      ),
      if (transport == ToyTransport.wifi) ...[
        const SizedBox(height: 16),
        WifiReceivePanel(viewModel: wifi),
      ],
      if (transport == ToyTransport.bluetooth) ...[
        const SizedBox(height: 14),
        BleConnectionPanel(
          viewModel: ble,
          remembered: bluetoothDevice,
          onConnect: onConnectBluetooth,
        ),
      ],
    ],
  );
}
