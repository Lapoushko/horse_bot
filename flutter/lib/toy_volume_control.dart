import 'package:flutter/material.dart';
import 'package:connection_impl/connection_impl.dart';

class ToyVolumeControl extends StatelessWidget {
  const ToyVolumeControl(this.speaker, {super.key, this.compact = false});
  final ToyVolume speaker;
  final bool compact;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: speaker,
    builder: (context, _) {
      if (!speaker.enabled) return const SizedBox.shrink();
      final level = speaker.value;
      final muted = level == 0;
      final icon = switch (level) {
        null => Icons.volume_mute_rounded,
        0 => Icons.volume_off_rounded,
        < 50 => Icons.volume_down_rounded,
        _ => Icons.volume_up_rounded,
      };
      final canRestore = speaker.restoreLevel != null;
      final toggle = IconButton(
        tooltip: muted ? 'Восстановить громкость' : 'Отключить звук',
        onPressed:
            level == null || (muted && !canRestore)
                ? null
                : muted
                ? speaker.restore
                : speaker.mute,
        icon: AnimatedSwitcher(
          duration: const Duration(milliseconds: 160),
          child: Icon(icon, key: ValueKey(icon)),
        ),
      );
      return Card(
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: 8,
            vertical: compact ? 2 : 10,
          ),
          child: Column(
            children: [
              if (!compact)
                const ListTile(dense: true, title: Text('Громкость игрушки')),
              Row(
                children: [
                  toggle,
                  Expanded(
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(end: (level ?? 0).toDouble()),
                      duration: const Duration(milliseconds: 90),
                      builder:
                          (context, current, _) => Slider(
                            value: current,
                            min: 0,
                            max: 100,
                            semanticFormatterCallback:
                                (v) => 'Громкость игрушки, ${v.round()}%',
                            onChanged:
                                level == null
                                    ? null
                                    : (v) => speaker.change(v.round()),
                            onChangeEnd:
                                level == null
                                    ? null
                                    : (v) {
                                      if (speaker.value != v.round()) {
                                        speaker.change(v.round());
                                      }
                                    },
                          ),
                    ),
                  ),
                  SizedBox(
                    width: 52,
                    child: Text(
                      level == null ? '—' : '$level%',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                ],
              ),
              if (!compact)
                Wrap(
                  children: [
                    TextButton(
                      onPressed: level != null && !muted ? speaker.mute : null,
                      child: const Text('Без звука'),
                    ),
                    TextButton(
                      onPressed: muted && canRestore ? speaker.restore : null,
                      child: Text(
                        canRestore
                            ? 'Вернуть ${speaker.restoreLevel}%'
                            : 'Вернуть звук',
                      ),
                    ),
                  ],
                ),
              if (speaker.error case final message?)
                Row(
                  children: [
                    Expanded(child: Text(message)),
                    IconButton(
                      tooltip: 'Обновить громкость',
                      onPressed: speaker.refresh,
                      icon: const Icon(Icons.refresh),
                    ),
                  ],
                ),
            ],
          ),
        ),
      );
    },
  );
}
