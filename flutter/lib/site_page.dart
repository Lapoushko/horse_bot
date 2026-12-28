import 'package:flutter/material.dart';
import 'package:connection_impl/connection_impl.dart';
import 'site_commands.dart';

String routeLabel(SiteRoute r) => switch (r) {
  SiteRoute.local => 'Локально',
  SiteRoute.hybrid => 'Гибридный',
  SiteRoute.cloud => 'Облако',
};

class SitePage extends StatefulWidget {
  const SitePage(this.store, this.test, {super.key, required this.supported});
  final SiteRegistry store;
  final bool supported;
  final Future<void> Function(SiteCard) test;
  @override
  State<SitePage> createState() => _SitePageState();
}

class _SitePageState extends State<SitePage> {
  SiteRegistry get store => widget.store;
  String query = '';
  Future<void> edit([SiteCard? original, bool copy = false]) async {
    final card = await Navigator.push<SiteCard>(
      context,
      MaterialPageRoute(builder: (_) => _Editor(original, copy)),
    );
    if (!mounted || card == null) return;
    final list = [...store.cards];
    if (copy || original == null) {
      list.insert(0, card);
    } else {
      list[list.indexOf(original)] = card;
    }
    await store.save(list);
  }

  Future<void> remove(SiteCard c) async {
    final yes = await showDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: Text('Удалить «${c.name}»?'),
            content: const Text(
              'Голосовые фразы перестанут открывать этот сайт.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Отмена'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Удалить'),
              ),
            ],
          ),
    );
    if (yes == true && mounted) await store.save([...store.cards]..remove(c));
  }

  void details(bool devices) {
    final phone = store.phone;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder:
          (_) => SafeArea(
            child: ListView(
              shrinkWrap: true,
              children: [
                ListTile(
                  title: Text(
                    devices ? 'Мои устройства' : 'История выполнения',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                if (devices) ...[
                  ListTile(
                    leading: const Icon(Icons.smartphone),
                    title: Text(phone.name),
                    subtitle: Text(
                      '${phone.type} · ${phone.online ? "Доступен" : "Недоступен"}\nОткрытие сайтов HTTPS',
                    ),
                  ),
                  const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text(
                      'Подключение других устройств и облачная доставка пока недоступны.',
                    ),
                  ),
                ] else if (store.history.isEmpty)
                  const ListTile(title: Text('История пуста'))
                else
                  for (final row in store.history)
                    ListTile(
                      leading: const Icon(Icons.history),
                      title: Text(row['name']),
                      subtitle: Text(
                        '${row["result"]} · ${row["time"].substring(0, 16).replaceFirst("T", " ")}',
                      ),
                    ),
              ],
            ),
          ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Команды сайтов')),
    body: ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final cards =
            store.cards
                .where(
                  (c) => [
                    c.name,
                    c.url,
                    ...c.phrases,
                  ].any((s) => s.toLowerCase().contains(query)),
                )
                .toList();
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Wrap(
              children: [
                TextButton.icon(
                  onPressed: () => details(true),
                  icon: const Icon(Icons.devices),
                  label: const Text('Мои устройства'),
                ),
                TextButton.icon(
                  onPressed: () => details(false),
                  icon: const Icon(Icons.history),
                  label: const Text('История'),
                ),
              ],
            ),
            SwitchListTile(
              title: const Text('Подтверждать открытие'),
              subtitle: const Text(
                'Запрашивать разрешение на телефоне перед каждым запуском',
              ),
              value: store.confirm,
              onChanged: (v) => store.save(store.cards, parental: v),
            ),
            if (!widget.supported)
              const ListTile(
                leading: Icon(Icons.bluetooth_searching),
                title: Text('Для запуска подключите игрушку с прошивкой v4.'),
              ),
            if (store.session == null)
              const ListTile(
                title: Text('Локальный профиль'),
                subtitle: Text(
                  'После входа будет доступен отдельный список команд владельца.',
                ),
              ),
            if (store.error case final e?) Text(e),
            FilledButton.icon(
              onPressed: store.ready && !store.saving ? () => edit() : null,
              icon: const Icon(Icons.add),
              label: const Text('Добавить сайт'),
            ),
            const SizedBox(height: 12),
            if (store.cards.isNotEmpty)
              TextField(
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  labelText: 'Поиск по названию, фразе или адресу',
                ),
                onChanged:
                    (v) => setState(() => query = v.trim().toLowerCase()),
              ),
            if (cards.isEmpty)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  store.cards.isEmpty
                      ? 'Добавьте первый сайт и придумайте фразу для его открытия.'
                      : 'Совпадений нет',
                  textAlign: TextAlign.center,
                ),
              ),
            for (final c in cards)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        secondary: const Icon(Icons.public),
                        title: Text(c.name),
                        subtitle: Text(
                          'Открыть сайт · ${routeLabel(c.route)}\nЭтот телефон',
                        ),
                        value: c.enabled,
                        onChanged:
                            (v) => store.save([
                              for (final x in store.cards)
                                if (x == c) c.toggle(v) else x,
                            ]),
                      ),
                      Text(
                        '«${c.phrases.first}»',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      if (c.phrases.length > 1)
                        Text(c.phrases.skip(1).join(' · ')),
                      Text(c.url, maxLines: 2, overflow: TextOverflow.ellipsis),
                      if (c.reply.isNotEmpty)
                        Text('Ответ игрушки — ${c.reply}'),
                      Wrap(
                        children: [
                          TextButton(
                            onPressed:
                                c.enabled && widget.supported && !store.saving
                                    ? () => widget.test(c)
                                    : null,
                            child: const Text('Проверить'),
                          ),
                          IconButton(
                            tooltip: 'Изменить',
                            onPressed: () => edit(c),
                            icon: const Icon(Icons.edit_outlined),
                          ),
                          IconButton(
                            tooltip: 'Дублировать',
                            onPressed: () => edit(c, true),
                            icon: const Icon(Icons.copy),
                          ),
                          IconButton(
                            tooltip: 'Удалить сайт',
                            onPressed: () => remove(c),
                            icon: const Icon(Icons.delete_outline),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}

class _Editor extends StatefulWidget {
  const _Editor(this.card, this.copy);
  final SiteCard? card;
  final bool copy;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  final form = GlobalKey<FormState>();
  late final c = widget.card;
  late String name = (c?.name ?? '') + (widget.copy ? ' — копия' : ''),
      url = c?.url ?? '',
      phrase = c?.phrases.first ?? '',
      other = c?.phrases.skip(1).join('\n') ?? '',
      reply = c?.reply ?? '';
  late SiteRoute route = c?.route ?? SiteRoute.local;
  late bool enabled = !widget.copy && (c?.enabled ?? true);
  Widget field(
    String title,
    String value,
    ValueChanged<String> set, {
    int lines = 1,
    int limit = 100,
    bool optional = false,
    bool address = false,
  }) => TextFormField(
    initialValue: value,
    onChanged: set,
    maxLines: lines,
    maxLength: limit,
    autocorrect: false,
    keyboardType: address ? TextInputType.url : null,
    decoration: InputDecoration(labelText: title),
    validator: (v) {
      if (address) {
        try {
          safeSite(v!.trim());
        } on FormatException catch (e) {
          return e.message;
        }
      } else if (!optional && sitePhrase(v ?? '').isEmpty) {
        return 'Заполните поле';
      }
      return null;
    },
  );
  void save() {
    if (!form.currentState!.validate()) return;
    final phrases = {
      phrase.trim(),
      ...other
          .split('\n')
          .map((s) => s.trim())
          .where((s) => sitePhrase(s).isNotEmpty),
    };
    Navigator.pop(
      context,
      SiteCard(
        siteId(),
        name.trim(),
        safeSite(url.trim()).toString(),
        phrases.toList(),
        reply.trim(),
        route,
        enabled,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(c == null || widget.copy ? 'Новый сайт' : 'Изменить сайт'),
    ),
    body: Form(
      key: form,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const ListTile(
            leading: Icon(Icons.public),
            title: Text('Открыть сайт'),
            subtitle: Text('Исполнитель — этот телефон'),
          ),
          field('Название', name, (v) => name = v),
          field('Адрес HTTPS', url, (v) => url = v, address: true, limit: 2048),
          field('Основная голосовая фраза', phrase, (v) => phrase = v),
          field(
            'Другие фразы, по одной в строке',
            other,
            (v) => other = v,
            lines: 3,
            limit: 600,
            optional: true,
          ),
          field(
            'Ответ игрушки после открытия',
            reply,
            (v) => reply = v,
            limit: 240,
            optional: true,
          ),
          DropdownButtonFormField<SiteRoute>(
            value: route,
            decoration: const InputDecoration(labelText: 'Способ доставки'),
            items: [
              for (final r in SiteRoute.values)
                DropdownMenuItem(
                  value: r,
                  enabled: r != SiteRoute.cloud,
                  child: Text(
                    r == SiteRoute.cloud
                        ? 'Облако (недоступно)'
                        : routeLabel(r),
                  ),
                ),
            ],
            onChanged: (r) => setState(() => route = r!),
          ),
          if (route == SiteRoute.hybrid)
            const Text('Сначала телефон. Облачный резерв пока недоступен.'),
          SwitchListTile(
            value: enabled,
            onChanged: (v) => setState(() => enabled = v),
            title: const Text('Команда включена'),
          ),
          FilledButton(onPressed: save, child: const Text('Сохранить')),
        ],
      ),
    ),
  );
}
