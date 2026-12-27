import 'package:commands_api/commands_api.dart';
import 'package:connection_api/connection_api.dart';

enum ToyVoice {
  soft('Мягкий', 'Тёплый и негромкий'),
  bright('Звонкий', 'Бодрый и выразительный'),
  calm('Спокойный', 'Низкий и размеренный');

  const ToyVoice(this.label, this.description);

  final String label;
  final String description;
}

enum ConversationStyle {
  friendly('Дружелюбный', 'Отвечает тепло и поддерживает разговор'),
  playful('Игривый', 'Шутит и предлагает игры'),
  concise('Краткий', 'Отвечает коротко и по делу');

  const ConversationStyle(this.label, this.description);

  final String label;
  final String description;
}

class ToyProfile {
  ToyProfile({
    required this.id,
    required this.name,
    required this.voice,
    required this.style,
    required List<ToyCommand> commands,
    this.preferredTransport,
    this.bluetoothDevice,
    this.systemVoice,
  }) : commands = List.unmodifiable(commands);

  final String id;
  final String name;
  final ToyVoice voice;
  final String? systemVoice;
  final ConversationStyle style;
  final List<ToyCommand> commands;
  final ToyTransport? preferredTransport;
  final ToyBleDevice? bluetoothDevice;

  ToyProfile copyWith({
    ToyVoice? voice,
    String? systemVoice,
    ConversationStyle? style,
    List<ToyCommand>? commands,
    ToyTransport? preferredTransport,
    ToyBleDevice? bluetoothDevice,
  }) => ToyProfile(
    id: id,
    name: name,
    voice: voice ?? this.voice,
    systemVoice: systemVoice ?? this.systemVoice,
    style: style ?? this.style,
    commands: commands ?? this.commands,
    preferredTransport: preferredTransport ?? this.preferredTransport,
    bluetoothDevice: bluetoothDevice ?? this.bluetoothDevice,
  );

  factory ToyProfile.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final commands = json['commands'];
    final transport = json['preferred_transport'];
    final bluetooth = json['bluetooth_device'];
    if (id is! String || name is! String || commands is! List) {
      throw const FormatException('Invalid toy profile');
    }

    return ToyProfile(
      id: id,
      name: name,
      voice: _enumByName(ToyVoice.values, json['voice']),
      systemVoice: json['system_voice'] as String?,
      style: _enumByName(ConversationStyle.values, json['style']),
      commands:
          commands.map((command) {
            if (command is! Map<String, dynamic>) {
              throw const FormatException('Invalid command');
            }
            return ToyCommand.fromJson(command);
          }).toList(),
      bluetoothDevice: switch (bluetooth) {
        {'id': final String id, 'name': final String name} when id.isNotEmpty =>
          (id: id, name: name),
        _ => null,
      },
      preferredTransport:
          transport == null
              ? null
              : _enumByName(ToyTransport.values, transport),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'voice': voice.name,
    if (systemVoice != null) 'system_voice': systemVoice,
    'style': style.name,
    'commands': [for (final command in commands) command.toJson()],
    'preferred_transport': preferredTransport?.name,
    if (bluetoothDevice case final device?)
      'bluetooth_device': {'id': device.id, 'name': device.name},
  };
}

T _enumByName<T extends Enum>(List<T> values, Object? name) {
  for (final value in values) {
    if (value.name == name) return value;
  }
  throw FormatException('Unknown $T value', name);
}

abstract interface class ToyProfilesRepository {
  Future<List<ToyProfile>> load();

  Future<void> save(List<ToyProfile> profiles);
}
