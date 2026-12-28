import 'dart:async';
import 'package:connection_impl/connection_impl.dart';
import 'package:flutter/services.dart';
import 'phrase_resolver.dart';
import 'site_commands.dart';

/// Only constructed for a trusted service origin from the build configuration.
/// Never infer the service origin from a spoken phrase or a site card.
class SiteRestApi implements SiteApi {
  SiteRestApi(this.gateway, this.service) {
    if (!CloudPhraseResolver.supportsLogin(gateway) ||
        service.scheme != 'https' ||
        service.host.isEmpty ||
        service.userInfo.isNotEmpty ||
        service.hasFragment ||
        service.hasQuery ||
        !['', '/'].contains(service.path)) {
      throw const FormatException('Проверьте адрес сервиса сайтов.');
    }
  }
  final Uri gateway, service;
  static const _vault = MethodChannel('esp32toy/owner_keys');
  String _storageId(CloudSession s) =>
      'site-controller:${service.origin}:${s.siteOwner}';
  Future<Map<String, String>> _controller(CloudSession s) async {
    final id = _storageId(s);
    final device = await _vault.invokeMethod<String>('read', {'id': '$id:id'});
    final key = await _vault.invokeMethod<String>('read', {'id': '$id:key'});
    if (device == null || key == null) {
      throw const FormatException('Телефон не зарегистрирован.');
    }
    return {'X-Device-Id': device, 'X-Device-Key': key};
  }

  Future<Map<String, dynamic>> _call(
    CloudSession s,
    String method,
    String path, {
    Map<String, Object> body = const {},
    Map<String, String>? query,
    bool controller = false,
  }) async {
    if (!s.isActiveFor(gateway) || s.siteOwner == null) {
      throw const CloudLoginRequired();
    }
    final headers = controller ? await _controller(s) : <String, String>{};
    final (code, data) = await ToyApiClient.post(
      service.replace(path: path, queryParameters: query),
      body,
      method: method,
      session: s,
      authGateway: gateway,
      deviceHeaders: headers,
      maxResponseBytes: 512000,
    );
    if (code == 401) throw const CloudLoginRequired();
    if (code == 409) {
      throw const FormatException(
        'Конфликт версий. Обновите список перед изменением.',
      );
    }
    if (code != 200 || data is! Map<String, dynamic>) {
      throw const FormatException('Сервис сайтов не подтвердил запрос.');
    }
    return data;
  }

  @override
  Future<void> register(CloudSession session, ExecutorDevice phone) async {
    final data = await _call(
      session,
      'POST',
      '/v1/devices',
      body: {
        'deviceId': phone.id,
        'name': phone.name,
        'platform': phone.type,
        'version': '0.1.0+26',
        'capabilities': [
          'controller',
          if (phone.actions.contains(ActionKind.openSite)) 'open_site',
        ],
      },
    );
    if (data['deviceId'] != phone.id || data['deviceKey'] is! String) {
      throw const FormatException('Некорректная регистрация.');
    }
    final id = _storageId(session);
    await _vault.invokeMethod<void>('write', {
      'id': '$id:key',
      'key': data['deviceKey'],
    });
    await _vault.invokeMethod<void>('write', {'id': '$id:id', 'key': phone.id});
  }

  @override
  Future<List<ExecutorDevice>> devices(CloudSession session) async {
    final data = await _call(session, 'GET', '/v1/devices');
    return [
      for (final d in data['devices'])
        if (d['revoked'] == false)
          ExecutorDevice(
            d['deviceId'],
            d['name'],
            d['platform'],
            d['online'] == true,
            {
              if ((d['capabilities'] as List).contains('open_site'))
                ActionKind.openSite,
            },
          ),
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> sync(CloudSession session) async {
    final snapshot = await _call(session, 'GET', '/v1/sites');
    final cards = List<Map<String, dynamic>>.from(snapshot['sites']);
    for (final c in cards) {
      if (c['url'] != null) safeSite(c['url']);
    }
    return cards;
  }

  @override
  Future<Map<String, dynamic>> put(
    CloudSession session,
    SiteCard card,
    String device, {
    int? revision,
  }) async {
    if (card.phrases.length > 16 ||
        [card.name, ...card.phrases].any((s) => s.length > 80)) {
      throw const FormatException(
        'Ограничение сервиса — 16 фраз до 80 символов.',
      );
    }
    return _call(
      session,
      revision == null ? 'POST' : 'PUT',
      '/v1/sites',
      body: {
        if (revision != null) ...{'siteId': card.id, 'revision': revision},
        'name': card.name,
        'url': safeSite(card.url).toString(),
        'deviceId': device,
        'aliases': card.phrases,
        'enabled': card.enabled,
        'route': card.route.name,
      },
    );
  }

  @override
  Future<void> delete(CloudSession session, String siteId, int revision) async {
    await _call(
      session,
      'DELETE',
      '/v1/sites',
      query: {'siteId': siteId, 'revision': '$revision'},
    );
  }

  @override
  Future<List<Map<String, dynamic>>> history(CloudSession session) async =>
      List<Map<String, dynamic>>.from(
        (await _call(session, 'GET', '/v1/history'))['jobs'],
      );
  Map<String, String> _query(SiteJob j) => {
    'deviceId': j.binding.device,
    'op': j.op,
  };
  SiteResult? _outcome(SiteJob j, Map data) {
    if (data['op'] != j.op ||
        data['siteId'] != j.binding.site ||
        data['deviceId'] != j.binding.device) {
      return SiteResult.unknown;
    }
    return switch (data['outcome']) {
      null => null,
      'OK' => SiteResult.ok,
      'DENIED' => SiteResult.denied,
      'UNAVAILABLE' => SiteResult.unavailable,
      _ => SiteResult.unknown,
    };
  }

  @override
  Future<SiteResult?> result(CloudSession session, SiteJob job) async =>
      _outcome(
        job,
        await _call(
          session,
          'GET',
          '/v1/jobs',
          query: _query(job),
          controller: true,
        ),
      );
  @override
  Future<void> cancel(CloudSession session, SiteJob job) async {
    await _call(
      session,
      'DELETE',
      '/v1/jobs',
      query: _query(job),
      controller: true,
    );
  }

  @override
  Future<SiteResult> submit(
    CloudSession session,
    SiteJob job,
    bool Function() current,
  ) async {
    if (!current() ||
        DateTime.now().millisecondsSinceEpoch ~/ 1000 >= job.expiresAt) {
      return SiteResult.denied;
    }
    final clock = Stopwatch()..start();
    try {
      final initial = await _call(
        session,
        'POST',
        '/v1/jobs',
        body: job.envelope(),
        controller: true,
      ).timeout(const Duration(seconds: 4));
      var outcome = _outcome(job, initial);
      while (outcome == null && clock.elapsedMilliseconds < 15000) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!current()) break;
        outcome = await result(
          session,
          job,
        ).timeout(const Duration(seconds: 2));
      }
      return outcome ?? SiteResult.unknown;
    } catch (_) {
      return SiteResult.unknown;
    } finally {
      if (!current()) {
        try {
          await cancel(session, job).timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
    }
  }
}
