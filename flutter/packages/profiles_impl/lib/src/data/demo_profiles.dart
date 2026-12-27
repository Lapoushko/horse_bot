import 'package:commands_api/commands_api.dart';
import 'package:profiles_api/profiles_api.dart';

final demoProfiles = List<ToyProfile>.unmodifiable([
  ToyProfile(
    id: 'demo-light',
    name: 'Свет',
    voice: ToyVoice.soft,
    style: ConversationStyle.friendly,
    commands: [
      ToyCommand(
        phrase: 'Световой танец',
        steps: const [
          [ToyAction.dance, ToyAction.blink],
          [ToyAction.blink],
        ],
      ),
    ],
  ),
  ToyProfile(
    id: 'demo-dance',
    name: 'Танец',
    voice: ToyVoice.bright,
    style: ConversationStyle.playful,
    commands: [
      ToyCommand(
        phrase: 'Потанцуй',
        steps: const [
          [ToyAction.dance],
        ],
      ),
    ],
  ),
]);
