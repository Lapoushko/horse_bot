import 'package:commands_api/commands_api.dart';

Future<void> runToyCommand(
  ToyCommand command,
  ToyActionExecutor executeAction, {
  void Function(int stepIndex)? onStepStarted,
}) async {
  for (var index = 0; index < command.steps.length; index++) {
    onStepStarted?.call(index);
    // Future.sync lets every action start even if one throws synchronously.
    await Future.wait<void>(
      command.steps[index].map(
        (action) => Future<void>.sync(() => executeAction(action)),
      ),
    );
  }
}
