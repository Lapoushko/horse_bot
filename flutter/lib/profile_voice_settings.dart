import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:profiles_api/profiles_api.dart';
import 'package:profiles_impl/profiles_impl.dart';

import 'phrase_resolver.dart';
import 'reply_audio.dart';

class ProfileVoiceSettings extends StatefulWidget {
  const ProfileVoiceSettings({
    super.key,
    required this.profile,
    required this.endpoint,
    required this.session,
    required this.saving,
    required this.saveStyle,
    required this.saveVoice,
    required this.saveSystemVoice,
  });
  final ToyProfile profile;
  final Uri? endpoint;
  final CloudSession? session;
  final bool saving;
  final Future<bool> Function(ConversationStyle) saveStyle;
  final Future<bool> Function(ToyVoice) saveVoice;
  final Future<bool> Function(String) saveSystemVoice;

  @override
  State<ProfileVoiceSettings> createState() => _ProfileVoiceSettingsState();
}

class _ProfileVoiceSettingsState extends State<ProfileVoiceSettings> {
  static const _speech = MethodChannel('esp32toy/speech');
  static const _playback = MethodChannel('esp32toy/recording');
  List<String> _voices = [];
  bool _busy = false;
  String? _notice;
  ConversationStyle? _remoteStyle;

  Uri? get _preferences {
    final endpoint = widget.endpoint;
    final session = widget.session;
    if (endpoint == null ||
        session == null ||
        !session.isActiveFor(endpoint) ||
        !session.profiles.contains(widget.profile.id)) {
      return null;
    }
    return endpoint.replace(path: '/v1/preferences');
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadPreferences());
    unawaited(_loadVoices());
  }

  Future<void> _loadVoices() async {
    try {
      final names = await _speech.invokeListMethod<String>('voices');
      if (mounted) setState(() => _voices = names ?? []);
    } on MissingPluginException {
      // The platform has no voice list.
    } on PlatformException {
      if (mounted) {
        setState(() => _notice = 'Не удалось получить список голосов.');
      }
    }
  }

  Future<void> _loadPreferences() async {
    final uri = _preferences;
    if (uri == null) return;
    setState(() => _busy = true);
    try {
      final (status, data) = await ToyApiClient.post(
        uri.replace(queryParameters: {'profile_id': widget.profile.id}),
        {},
        method: 'GET',
        session: widget.session,
        maxResponseBytes: 16384,
      );
      if (!mounted) return;
      if (status != 200) throw const FormatException();
      final preferences = data is Map ? (data['preferences'] ?? data) : null;
      final style = preferences is Map ? preferences['style'] : null;
      final voice = preferences is Map ? preferences['voice'] : null;
      for (final option in ToyVoice.values) {
        if (option.name == voice && option != widget.profile.voice) {
          await widget.saveVoice(option);
          if (!mounted) return;
          break;
        }
      }
      for (final option in ConversationStyle.values) {
        if (option.name == style && option != widget.profile.style) {
          if (await widget.saveStyle(option) && mounted) {
            setState(() => _remoteStyle = option);
          }
          break;
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() => _notice = 'Не удалось загрузить настройки сервера.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save(
    ConversationStyle style,
    ToyVoice voice,
    Future<bool> Function() local,
  ) async {
    final uri = _preferences;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      if (uri != null) {
        final (status, _) = await ToyApiClient.post(
          uri,
          {
            'profile_id': widget.profile.id,
            'voice': voice.name,
            'style': style.name,
          },
          method: 'PUT',
          session: widget.session,
          maxResponseBytes: 16384,
        );
        if (status < 200 || status >= 300) throw const FormatException();
      }
      if (!mounted) return;
      if (await local() && mounted) {
        setState(() {
          _remoteStyle = style;
          _notice =
              uri == null
                  ? 'Сохранено на телефоне. Для синхронизации войди на сервер.'
                  : null;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              _notice =
                  'Не удалось сохранить настройки на сервере. Повтори выбор.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _preview() async {
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final wav = await replyAudio(
        null,
        'Привет! Давай поиграем.',
        voice: widget.profile.systemVoice,
      );
      if (mounted) await _playback.invokeMethod<void>('play', wav);
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              _notice =
                  'Предпрослушивание недоступно. Проверь русский голос Android.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = widget.profile;
    final locked = _busy || widget.saving;
    final selected =
        _voices.contains(profile.systemVoice) ? profile.systemVoice : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ProfileSettingsView(
          profile: profile.copyWith(style: _remoteStyle),
          onStyleChanged:
              locked
                  ? null
                  : (style) => _save(
                    style,
                    profile.voice,
                    () => widget.saveStyle(style),
                  ),
          onVoiceChanged:
              locked
                  ? null
                  : (voice) => _save(
                    profile.style,
                    voice,
                    () => widget.saveVoice(voice),
                  ),
        ),
        if (_voices.isNotEmpty)
          DropdownButton<String>(
            isExpanded: true,
            value: selected,
            hint: const Text('Системный голос Android'),
            items: [
              for (final name in _voices)
                DropdownMenuItem(value: name, child: Text(name)),
            ],
            onChanged:
                locked
                    ? null
                    : (voice) {
                      if (voice != null) {
                        unawaited(widget.saveSystemVoice(voice));
                      }
                    },
          )
        else
          TextButton(
            onPressed: locked ? null : _loadVoices,
            child: const Text('Обновить список голосов'),
          ),
        if (selected == null && profile.systemVoice != null)
          const Text(
            'Выбранный голос недоступен. Используется системный русский голос.',
          ),
        OutlinedButton(
          onPressed: locked ? null : _preview,
          child: const Text('Прослушать голос'),
        ),
        if (_notice case final notice?) Text(notice),
      ],
    );
  }
}
