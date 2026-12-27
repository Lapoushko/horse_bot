import 'package:commands_api/commands_api.dart';

List<ToyCommand>? updateProfileCommand(
  List<ToyCommand> commands,
  ToyCommand command, {
  ToyCommand? original,
}) {
  final index = original == null ? -1 : commands.indexOf(original);
  if (original != null && index == -1) return null;

  final key = normalizePhrase(command.phrase);
  for (final (position, existing) in commands.indexed) {
    if (position != index && normalizePhrase(existing.phrase) == key) {
      return null;
    }
  }

  final updated = [...commands];
  if (index == -1) {
    updated.add(command);
  } else {
    updated[index] = command;
  }
  return updated;
}
