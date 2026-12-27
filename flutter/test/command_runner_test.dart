import 'dart:async';

import 'package:commands_api/commands_api.dart';
import 'package:commands_impl/commands_impl.dart';
import 'package:profiles_impl/profiles_impl.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'the sample keeps server step order and repeats actions across steps',
    () {
      final command = demoProfiles.first.commands.single;
      final json = {
        'phrase': 'Световой танец',
        'steps': [
          ['dance', 'blink'],
          ['blink'],
        ],
      };

      expect(command.toJson(), json);
      expect(ToyCommand.fromJson(json).steps, command.steps);
      expect(
        ToyCommand.fromJson({'phrase': 'Помигай', 'action': 'blink'}).steps,
        [
          [ToyAction.blink],
        ],
      );
    },
  );

  test('actions start together and next step waits for both', () async {
    final dance = Completer<void>();
    final firstBlink = Completer<void>();
    final secondBlink = Completer<void>();
    final steps = <int>[];
    final started = <ToyAction>[];

    final finished = runToyCommand(demoProfiles.first.commands.single, (
      action,
    ) {
      started.add(action);
      if (action == ToyAction.dance) return dance.future;
      return steps.length == 1 ? firstBlink.future : secondBlink.future;
    }, onStepStarted: steps.add);

    expect(started, [ToyAction.dance, ToyAction.blink]);
    expect(steps, [0]);

    firstBlink.complete();
    await Future<void>.delayed(Duration.zero);
    expect(steps, [0]);

    dance.complete();
    await Future<void>.delayed(Duration.zero);
    expect(steps, [0, 1]);
    expect(started, [ToyAction.dance, ToyAction.blink, ToyAction.blink]);

    secondBlink.complete();
    await finished;
  });

  test(
    'a synchronous failure waits for its sibling and stops the plan',
    () async {
      final blink = Completer<void>();
      final failure = StateError('dance failed');
      final steps = <int>[];
      final started = <ToyAction>[];
      var finished = false;

      final plan = runToyCommand(demoProfiles.first.commands.single, (action) {
        started.add(action);
        if (action == ToyAction.dance) throw failure;
        return blink.future;
      }, onStepStarted: steps.add);

      final handled = plan.then<void>(
        (_) => fail('The plan should return the action error'),
        onError: (Object error) {
          expect(error, same(failure));
          finished = true;
        },
      );

      await Future<void>.delayed(Duration.zero);
      expect(started, [ToyAction.dance, ToyAction.blink]);
      expect(finished, isFalse);

      blink.complete();
      await handled;
      expect(steps, [0]);
      expect(finished, isTrue);
    },
  );
}
