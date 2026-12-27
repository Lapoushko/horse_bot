import 'package:flutter/material.dart';
import 'package:profiles_api/profiles_api.dart';
import 'package:settings_ui/settings_ui.dart';

class ProfileSettingsView extends StatelessWidget {
  const ProfileSettingsView({
    super.key,
    required this.profile,
    this.onVoiceChanged,
    this.onStyleChanged,
  });

  final ToyProfile profile;
  final ValueChanged<ToyVoice>? onVoiceChanged;
  final ValueChanged<ConversationStyle>? onStyleChanged;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      SettingsChoice<ToyVoice>(
        icon: Icons.record_voice_over_outlined,
        title: 'Голос',
        value: profile.voice,
        options: ToyVoice.values,
        label: (voice) => voice.label,
        description: profile.voice.description,
        onChanged: onVoiceChanged,
      ),
      const SizedBox(height: 12),
      SettingsChoice<ConversationStyle>(
        icon: Icons.chat_bubble_outline_rounded,
        title: 'Стиль общения',
        value: profile.style,
        options: ConversationStyle.values,
        label: (style) => style.label,
        description: profile.style.description,
        onChanged: onStyleChanged,
      ),
      const SizedBox(height: 14),
      const Text('Настройки сохраняются на этом устройстве.'),
    ],
  );
}
