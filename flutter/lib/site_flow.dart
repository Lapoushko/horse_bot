part of 'toy_home.dart';

extension _SiteFlow on _ToyHomeState {
  String _scope(ToyProfile profile) {
    final user = _session;
    final endpoint = _effectiveEndpoint;
    final identity =
        user != null && endpoint != null && user.isActiveFor(endpoint)
            ? user.siteOwner
            : null;
    return '${identity ?? "local"}:${profile.id}';
  }

  SiteRegistry _registryFor(ToyProfile profile) {
    final scope = _scope(profile);
    if (_registry?.scope != scope || _registry?.session != _session) {
      _registry?.revoke();
      final store = _registry = SiteRegistry(scope, session: _session);
      store.addListener(_scheduleSites);
      _scheduleSites();
      unawaited(store.load());
    }
    return _registry!;
  }

  bool _valid(SiteRegistry store) =>
      mounted &&
      !store.revoked &&
      store == _registry &&
      store.session == _session &&
      store.scope == _scope(_viewModel.selectedProfile);
  void _scheduleSites() {
    if (!mounted) return;
    scheduleMicrotask(_syncSites);
  }

  Future<void> _syncSites() async {
    final mic = _activeMic, store = _registry;
    if (!mounted ||
        store == null ||
        !store.ready ||
        !_valid(store) ||
        mic == null ||
        mic.sites == null ||
        !mic.canRegisterSites) {
      return;
    }
    final version = (mic, store, store.revision);
    if (_registered == version || _registering != null) return;
    _registering = version;
    try {
      await mic.registerSites(store.entries);
      if (_valid(store) && mic == _activeMic && mic.canRegisterSites) {
        _registered = version;
      }
    } catch (_) {
      if (_valid(store) && mic == _activeMic) {
        _phrase.showMessage(
          'Не удалось зарегистрировать сайты. Проверьте подключение.',
        );
      }
    } finally {
      _registering = null;
      if (mounted &&
          (mic != _activeMic ||
              _registry != store ||
              store.revision != version.$3)) {
        _scheduleSites();
      }
    }
  }

  Future<bool> _trySite(String text, {int? generation}) async {
    final store = _registry;
    if (store == null || !_valid(store)) return false;
    final matches = store.cards.where((c) => c.matches(text)).toList();
    if (matches.isEmpty) return false;
    final board = _activeMic;
    final selected =
        matches.length == 1
            ? matches.single
            : await showDialog<SiteCard>(
              context: context,
              builder:
                  (ctx) => SimpleDialog(
                    title: const Text('Какой сайт открыть?'),
                    children: [
                      for (final c in matches)
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(ctx, c),
                          child: Text('${c.name}\n${c.url}'),
                        ),
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(ctx),
                        child: const Text('Отмена'),
                      ),
                    ],
                  ),
            );
    if (!_valid(store) || board != _activeMic) return true;
    if (selected == null) {
      if (generation != null) await board?.stopVoice(generation: generation);
    } else {
      await _runSite(selected, generation: generation);
    }
    return true;
  }

  Future<void> _runSite(SiteCard c, {int? generation}) async {
    final store = _registry, board = _activeMic;
    if (store == null || !_valid(store) || !store.permits(c)) return;
    void message(String text) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(text)));
      }
    }

    if (board == null || !board.armed || board.sites == null) {
      if (generation != null) await board?.stopVoice(generation: generation);
      message('Подключите игрушку с прошивкой v4 и поддержкой сайтов.');
      return;
    }
    if (generation != null && board.replyGeneration != generation) return;
    if (_runningSite ||
        board.busy ||
        generation == null && board.turn != null) {
      if (generation != null &&
          board.replyGeneration == generation &&
          !board.busy) {
        await board.stopVoice(generation: generation);
      }
      message('Дождитесь окончания текущей команды.');
      return;
    }
    _runningSite = true;
    int? token = generation;
    bool current() =>
        _valid(store) &&
        board == _activeMic &&
        store.permits(c) &&
        (token == null || board.replyGeneration == token);
    try {
      if (store.confirm) {
        final yes = await showDialog<bool>(
          context: context,
          builder:
              (ctx) => AlertDialog(
                title: Text('Открыть «${c.name}»?'),
                content: Text(c.url),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Отмена'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('Открыть'),
                  ),
                ],
              ),
        );
        if (!current()) return;
        if (yes != true) {
          if (token != null) await board.stopVoice(generation: token);
          await store.record(c, 'Отменено');
          return;
        }
      }
      if (!current()) return;
      if (token == null) await _syncSites();
      final binding = store.binding(c);
      final slot = board.sites!.slot(binding);
      if (slot == null || board.sites!.registering) {
        throw const FormatException(
          'Команда ещё не зарегистрирована на игрушке.',
        );
      }
      if (!current() || token == null && board.turn != null) return;
      token ??= await board.request();
      if (!current()) return;
      final clips = <Uint8List>[];
      if (c.reply.isNotEmpty) {
        try {
          clips.add(
            await replyAudio(
              null,
              c.reply,
              voice: _viewModel.selectedProfile.systemVoice,
            ),
          );
        } on FormatException {
          message('Синтез речи недоступен. Команда выполнится без озвучки.');
        }
      }
      if (!current()) return;
      await board.perform(
        token,
        [
          ['open_site'],
          if (clips.isNotEmpty) ['say'],
        ],
        clips,
        siteSlot: slot,
        dispatch:
            (b, op, path, live) => store.execute(
              b,
              op,
              path,
              () => live() && current() && b == binding,
            ),
      );
    } catch (e) {
      if (token != null && mounted && board == _activeMic) {
        await board.stopVoice(generation: token);
      }
      message(
        e is FormatException
            ? e.message
            : 'Не удалось выполнить команду сайта.',
      );
    } finally {
      if (token != null &&
          mounted &&
          board == _activeMic &&
          board.turn != null &&
          token == board.replyGeneration &&
          !board.busy) {
        await board.stopVoice(generation: token);
      }
      _runningSite = false;
      _scheduleSites();
    }
  }

  Future<void> _phonePhrase() async {
    if (_phoneBusy || !mounted) return;
    final text = _phrase.text.text.trim();
    if (text.isEmpty) return;
    _phoneBusy = true;
    final board = _activeMic, profile = _viewModel.selectedProfile;
    int? gen;
    try {
      if (await _trySite(text) || !mounted) return;
      if (board != null && board.v2) {
        if (board.turn != null || board.busy) {
          throw const FormatException('Игрушка занята.');
        }
        gen = await board.request();
      }
      final local =
          profile.commands
              .where(
                (c) => comparablePhrase(c.phrase) == comparablePhrase(text),
              )
              .firstOrNull;
      final response =
          local != null
              ? CloudPhraseReply(plan: local, message: local.phrase)
              : await widget.requestPhrase(
                profile.id,
                text,
                endpoint: _effectiveEndpoint,
                session: _session,
                dialogue: true,
              );
      if (!mounted ||
          board != _activeMic ||
          profile != _viewModel.selectedProfile) {
        return;
      }
      _phrase.showMessage(response.message ?? response.spokenText);
      if (board != null) {
        await _perform(response, profile, !board.wifi, generation: gen);
      }
    } catch (e) {
      if (gen != null && mounted && board == _activeMic) {
        await board?.stopVoice(generation: gen);
      }
      if (mounted) {
        _phrase.showMessage(
          e is FormatException
              ? e.message
              : 'Проверьте вход на сервер и подключение игрушки.',
        );
      }
    } finally {
      _phoneBusy = false;
    }
  }
}
