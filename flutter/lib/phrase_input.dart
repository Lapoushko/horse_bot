import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:speech_to_text/speech_to_text.dart';

class PhraseInput extends ChangeNotifier {
  final text = TextEditingController();
  final _speech = SpeechToText();
  bool _closed = false;
  bool listening = false;
  bool stopping = false;
  int _generation = 0;
  int _segment = 0;
  String? _locale;
  String _committed = '';
  String _partial = '';
  Timer? _next;
  Completer<void>? _stopSignal;
  String? message;

  bool get supportsSpeech => Platform.isAndroid || Platform.isIOS;

  Future<void> startVoice() async {
    if (listening || stopping || _closed) return;
    final generation = ++_generation;
    listening = true;
    text.clear();
    _committed = '';
    _partial = '';
    message = null;
    notifyListeners();
    try {
      final ready = await _speech.initialize(
        options: [SpeechToText.androidNoBluetooth],
        onStatus: (status) {
          if (status == 'done') _segmentEnded();
        },
        onError: (error) {
          if (_closed || !listening || stopping) return;
          if (const {
            'error_no_match',
            'error_speech_timeout',
            'error_busy',
          }.contains(error.errorMsg)) {
            _segmentEnded();
          } else {
            _fail();
          }
        },
      );
      if (_closed || generation != _generation || stopping) return;
      if (!ready) {
        _fail();
        return;
      }
      _locale = null;
      for (final locale in await _speech.locales()) {
        if (locale.localeId.toLowerCase().startsWith('ru')) {
          _locale = locale.localeId;
          break;
        }
      }
      if (!_closed && generation == _generation && !stopping) {
        await _listen(generation);
      }
    } catch (_) {
      if (!_closed && generation == _generation && !stopping) _fail();
    }
  }

  Future<void> _listen(int generation) async {
    final segment = ++_segment;
    try {
      await _speech.listen(
        localeId: _locale,
        listenOptions: SpeechListenOptions(
          partialResults: true,
          cancelOnError: false,
          listenMode: ListenMode.dictation,
        ),
        onResult: (result) {
          if (_closed || generation != _generation || segment != _segment) {
            return;
          }
          _partial = result.recognizedWords.trim();
          if (result.finalResult) {
            _commit();
          } else {
            _render();
          }
        },
      );
    } catch (_) {
      if (!_closed && generation == _generation && !stopping) _fail();
    }
  }

  void _segmentEnded() {
    if (_closed) return;
    if (stopping) {
      final signal = _stopSignal;
      if (signal != null && !signal.isCompleted) signal.complete();
    } else if (listening) {
      _commit();
      final generation = _generation;
      _next?.cancel();
      _next = Timer(const Duration(milliseconds: 450), () {
        if (!_closed && listening && !stopping && generation == _generation) {
          unawaited(_listen(generation));
        }
      });
    }
  }

  void _render() {
    final value = [
      _committed,
      _partial,
    ].where((part) => part.isNotEmpty).join(' ');
    if (value.isNotEmpty) text.text = value;
  }

  void _commit() {
    if (_partial.isNotEmpty) {
      _committed = [
        _committed,
        _partial,
      ].where((part) => part.isNotEmpty).join(' ');
      _partial = '';
      _render();
    }
  }

  Future<void> stopVoice({VoidCallback? submit}) async {
    if (!listening || stopping || _closed) return;
    final generation = _generation;
    stopping = true;
    _next?.cancel();
    notifyListeners();
    final signal = _stopSignal = Completer<void>();
    try {
      if (_speech.isListening) {
        await _speech.stop();
        await signal.future.timeout(const Duration(seconds: 3));
      }
    } catch (_) {
      // Keep the most recent partial transcription if finalization fails.
    }
    if (_closed || generation != _generation) return;
    _commit();
    ++_generation;
    _stopSignal = null;
    stopping = false;
    listening = false;
    showMessage(_committed.isEmpty ? 'Фраза не распознана.' : null);
    if (_committed.isNotEmpty) {
      submit?.call();
    }
  }

  void _fail() {
    cancelVoice();
    showMessage('Распознавание речи недоступно. Можно ввести фразу текстом.');
  }

  void cancelVoice() {
    ++_generation;
    _next?.cancel();
    final signal = _stopSignal;
    if (signal != null && !signal.isCompleted) signal.complete();
    _stopSignal = null;
    if (!listening && !stopping) return;
    listening = false;
    stopping = false;
    unawaited(_speech.cancel().catchError((Object _) {}));
    if (!_closed) notifyListeners();
  }

  void showMessage(String? value) {
    message = value;
    notifyListeners();
  }

  @override
  void dispose() {
    _closed = true;
    cancelVoice();
    text.dispose();
    super.dispose();
  }
}

class PhraseInputPanel extends StatelessWidget {
  const PhraseInputPanel({
    super.key,
    required this.input,
    required this.onRun,
    required this.onSend,
  });

  final PhraseInput input;
  final VoidCallback? onRun;
  final VoidCallback? onSend;

  @override
  Widget build(BuildContext context) {
    final message = input.message;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: input.text,
          decoration: InputDecoration(
            labelText: 'Фраза для игрушки',
            hintText: 'Световой танец',
            suffixIcon:
                input.supportsSpeech
                    ? IconButton(
                      tooltip:
                          input.listening
                              ? 'Остановить запись'
                              : 'Произнести фразу',
                      icon: Icon(
                        input.listening
                            ? Icons.stop_circle_outlined
                            : Icons.mic_outlined,
                      ),
                      onPressed:
                          input.listening
                              ? (input.stopping
                                  ? null
                                  : () =>
                                      input.stopVoice(submit: onRun ?? onSend))
                              : input.startVoice,
                    )
                    : null,
          ),
          textInputAction: TextInputAction.send,
          onSubmitted:
              onSend == null || input.listening ? null : (_) => onSend!(),
        ),
        if (input.listening)
          Text(input.stopping ? 'Завершаю распознавание…' : 'Слушаю…'),
        if (message != null) Text(message),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: input.listening ? null : onSend,
          child: const Text('Отправить на сервер'),
        ),
        OutlinedButton(
          onPressed: input.listening ? null : onRun,
          child: const Text('Выполнить фразу'),
        ),
      ],
    );
  }
}
