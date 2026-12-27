import 'package:commands_api/commands_api.dart';
import 'package:flutter/material.dart';

import 'phrase_resolver.dart';

class PhraseServerDialog extends StatefulWidget {
  const PhraseServerDialog({super.key, this.address});

  final String? address;

  @override
  State<PhraseServerDialog> createState() => _PhraseServerDialogState();
}

class _PhraseServerDialogState extends State<PhraseServerDialog> {
  final _form = GlobalKey<FormState>();
  late final _address = TextEditingController(text: widget.address);

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    Navigator.of(context).pop(
      CloudPhraseResolver.parseServerAddress(_address.text)?.toString() ?? '',
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Адрес сервера'),
    content: Form(
      key: _form,
      child: TextFormField(
        controller: _address,
        keyboardType: TextInputType.url,
        autocorrect: false,
        decoration: const InputDecoration(labelText: 'HTTPS-адрес'),
        onFieldSubmitted: (_) => _save(),
        validator: (value) {
          if (value == null || value.trim().isEmpty) return null;
          return CloudPhraseResolver.parseServerAddress(value) == null
              ? 'Введи корректный HTTPS-адрес.'
              : null;
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(onPressed: _save, child: const Text('Сохранить')),
    ],
  );
}

class PhraseServerLoginDialog extends StatefulWidget {
  const PhraseServerLoginDialog({
    super.key,
    required this.endpoint,
    required this.signIn,
  });

  final Uri endpoint;
  final CloudLogin signIn;

  @override
  State<PhraseServerLoginDialog> createState() =>
      _PhraseServerLoginDialogState();
}

class _PhraseServerLoginDialogState extends State<PhraseServerLoginDialog> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _sending = false;
  String? _error;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    if (_sending) return;
    final username = _username.text.trim();
    final password = _password.text;
    if (username.isEmpty || password.isEmpty) {
      setState(() => _error = 'Введи логин и пароль владельца.');
      return;
    }
    setState(() {
      _error = null;
      _sending = true;
    });
    try {
      final session = await widget.signIn(widget.endpoint, username, password);
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.of(context).pop(session);
      }
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) setState(() => _error = 'Не удалось войти на сервер.');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Вход владельца'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(widget.endpoint.origin),
        TextField(
          controller: _username,
          enabled: !_sending,
          autocorrect: false,
          textInputAction: TextInputAction.next,
          decoration: const InputDecoration(labelText: 'Логин'),
        ),
        TextField(
          controller: _password,
          enabled: !_sending,
          obscureText: true,
          onSubmitted: (_) => _signIn(),
          decoration: const InputDecoration(labelText: 'Пароль'),
        ),
        if (_error case final error?)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Semantics(
              liveRegion: true,
              child: Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(
        onPressed: _sending ? null : _signIn,
        child: Text(_sending ? 'Вход…' : 'Войти'),
      ),
    ],
  );
}

class PhraseServerReplyView extends StatelessWidget {
  const PhraseServerReplyView({super.key, required this.reply, this.onRunPlan});

  final CloudPhraseReply reply;
  final ValueChanged<ToyCommand>? onRunPlan;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final plan = reply.plan;
    final message = reply.message;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Ответ сервера', style: theme.textTheme.titleMedium),
            if (reply.transcript case final transcript?)
              SelectableText('Распознано: $transcript'),
            if (message != null) SelectableText(message),
            if (plan != null) ...[
              for (final (index, actions) in plan.steps.indexed)
                Text(
                  'Шаг ${index + 1} · ${actions.map((action) => action.label).join(' + ')}',
                ),
              if (onRunPlan != null)
                TextButton(
                  onPressed: () => onRunPlan!(plan),
                  child: const Text('Выполнить план на ESP32'),
                )
              else
                const Text(
                  'План можно запустить, когда ESP32 на связи и свободна.',
                ),
            ],
          ],
        ),
      ),
    );
  }
}
