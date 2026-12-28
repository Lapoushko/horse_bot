import 'package:flutter/material.dart';
import 'package:connection_impl/connection_impl.dart';

class WifiSetupPage extends StatefulWidget {
  const WifiSetupPage(this.net, {super.key});
  final WifiSetup net;
  @override
  State<WifiSetupPage> createState() => _WifiSetupPageState();
}

class _WifiSetupPageState extends State<WifiSetupPage> {
  WifiSetup get net => widget.net;
  @override
  void initState() {
    super.initState();
    net.refresh();
  }

  Future<void> connect(String hex, [String? password]) async {
    if (await net.connect(hex, pass: password) && mounted) {
      Navigator.pop(context, true);
    }
  }

  Future<void> credentials([String? hex]) async {
    final data = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _Credentials(hex),
    );
    if (mounted && data != null) await connect(data.$1, data.$2);
  }

  Future<void> remove([String? hex]) async {
    final yes = await showDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: Text(
              hex == null
                  ? 'Сбросить Wi-Fi игрушки?'
                  : 'Забыть сеть «${WifiSetup.label(hex)}»?',
            ),
            content: Text(
              hex == null
                  ? 'Все сохранённые сети будут удалены. Привязка и громкость сохранятся.'
                  : 'Для повторного подключения потребуется пароль.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(hex == null ? 'Сбросить' : 'Забыть'),
              ),
            ],
          ),
    );
    if (yes == true && mounted) {
      if (hex == null) {
        await net.reset();
      } else {
        await net.forget(hex);
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: net,
    builder: (context, _) {
      final blocked = net.busy || net.disconnected;
      final current = net.current;
      final status = switch (net.state) {
        'online' => 'Подключено',
        'scanning' => 'Поиск',
        'joining' => 'Подключение',
        _ => 'Нет подключения',
      };
      return PopScope(
        canPop: !net.busy,
        child: Scaffold(
          appBar: AppBar(
            title: const Text('Wi-Fi игрушки'),
            actions: [
              IconButton(
                tooltip: 'Обновить',
                onPressed: blocked ? null : net.refresh,
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                if (net.task case final task?) ...[
                  const LinearProgressIndicator(),
                  ListTile(
                    title: Text('$task…'),
                    trailing:
                        task == 'Подключение'
                            ? TextButton(
                              onPressed: net.cancel,
                              child: const Text('Отменить'),
                            )
                            : null,
                  ),
                ],
                if (net.disconnected || net.error != null)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      net.disconnected
                          ? 'Подключитесь по Bluetooth заново.'
                          : net.error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      Card(
                        child: Column(
                          children: [
                            ListTile(
                              leading: Icon(
                                net.state == 'online'
                                    ? Icons.wifi
                                    : Icons.wifi_off,
                              ),
                              title: Text(
                                current == null
                                    ? status
                                    : WifiSetup.label(current),
                              ),
                              subtitle: Text('$status · 2,4 ГГц'),
                            ),
                            ListTile(
                              title: const Text('Доступ в интернет'),
                              subtitle: Text(switch (net.internet) {
                                'ok' => 'GitHub доступен по HTTPS',
                                'failed' => 'Нет ответа от GitHub',
                                'checking' => 'Проверяем…',
                                _ => 'Проверка через GitHub',
                              }),
                              trailing: TextButton(
                                onPressed:
                                    blocked || net.state != 'online'
                                        ? null
                                        : net.check,
                                child: const Text('Проверить'),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (current != null && net.state == 'online')
                        TextButton.icon(
                          onPressed:
                              blocked
                                  ? null
                                  : () => Navigator.pop(context, true),
                          icon: const Icon(Icons.wifi),
                          label: const Text('Управлять по Wi-Fi'),
                        ),
                      const SizedBox(height: 16),
                      Text(
                        'Сохранённые сети · ${net.saved.length}/5',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      for (final hex in net.saved)
                        ListTile(
                          leading: Icon(
                            current == hex
                                ? Icons.check_circle_outline
                                : Icons.wifi,
                          ),
                          title: Text(WifiSetup.label(hex)),
                          subtitle: Text(
                            current == hex ? 'Текущая сеть' : 'Подключиться',
                          ),
                          onTap:
                              blocked || current == hex
                                  ? null
                                  : () => connect(hex),
                          trailing: IconButton(
                            tooltip: 'Забыть сеть',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: blocked ? null : () => remove(hex),
                          ),
                        ),
                      const SizedBox(height: 12),
                      FilledButton.tonalIcon(
                        onPressed: blocked ? null : net.scan,
                        icon: const Icon(Icons.search),
                        label: const Text('Найти сети через игрушку'),
                      ),
                      OutlinedButton.icon(
                        onPressed: blocked ? null : () => credentials(),
                        icon: const Icon(Icons.add),
                        label: const Text('Скрытая сеть'),
                      ),
                      for (final ap in net.found)
                        ListTile(
                          leading: Icon(
                            ap.signal >= -60
                                ? Icons.signal_wifi_4_bar
                                : ap.signal >= -75
                                ? Icons.network_wifi_3_bar
                                : Icons.network_wifi_1_bar,
                          ),
                          title: Text(
                            ap.hex == '-'
                                ? 'Скрытая сеть'
                                : WifiSetup.label(ap.hex),
                          ),
                          subtitle: Text(
                            '${ap.signal} дБм · ${ap.supported ? "WPA2/WPA3" : "Не поддерживается"}',
                          ),
                          onTap:
                              blocked || !ap.supported
                                  ? null
                                  : () => credentials(
                                    ap.hex == '-' ? null : ap.hex,
                                  ),
                        ),
                      TextButton(
                        onPressed:
                            blocked || net.saved.isEmpty
                                ? null
                                : () => remove(),
                        child: const Text('Сбросить настройки Wi-Fi'),
                      ),
                      const Text(
                        'После подключения управление перейдёт на Wi-Fi. Телефон должен быть в той же локальной сети.',
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _Credentials extends StatefulWidget {
  const _Credentials(this.hex);
  final String? hex;
  @override
  State<_Credentials> createState() => _CredentialsState();
}

class _CredentialsState extends State<_Credentials> {
  final name = TextEditingController(), pass = TextEditingController();
  bool hidden = true;
  String? error;
  void submit() {
    try {
      final hex = widget.hex ?? WifiSetup.ssid(name.text);
      WifiSetup.password(pass.text);
      Navigator.pop(context, (hex, pass.text));
    } on FormatException catch (e) {
      setState(() => error = e.message);
    }
  }

  @override
  void dispose() {
    pass.clear();
    pass.dispose();
    name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(
      widget.hex == null ? 'Скрытая сеть' : WifiSetup.label(widget.hex!),
    ),
    content: SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.hex == null)
            TextField(
              controller: name,
              autocorrect: false,
              decoration: const InputDecoration(labelText: 'Имя сети'),
            ),
          TextField(
            controller: pass,
            obscureText: hidden,
            enableSuggestions: false,
            autocorrect: false,
            autofillHints: null,
            onSubmitted: (_) => submit(),
            decoration: InputDecoration(
              labelText: 'Пароль Wi-Fi',
              suffixIcon: IconButton(
                tooltip: hidden ? 'Показать пароль' : 'Скрыть пароль',
                onPressed: () => setState(() => hidden = !hidden),
                icon: Icon(hidden ? Icons.visibility : Icons.visibility_off),
              ),
            ),
          ),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(onPressed: submit, child: const Text('Подключить')),
    ],
  );
}
