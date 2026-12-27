import 'dart:async';
import 'dart:io';

import 'package:commands_api/commands_api.dart';
import 'package:commands_impl/commands_impl.dart';
import 'package:database/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:profiles_api/profiles_api.dart';
import 'package:profiles_impl/profiles_impl.dart';

class _TestRepository implements ToyProfilesRepository {
  List<ToyProfile> profiles = demoProfiles;
  final pendingSave = Completer<void>();
  int saveCalls = 0;

  @override
  Future<List<ToyProfile>> load() async => profiles;

  @override
  Future<void> save(List<ToyProfile> profiles) async {
    if (saveCalls++ == 0) await pendingSave.future;
    this.profiles = profiles;
  }
}

void main() {
  test(
    'profile changes are published only after persistence succeeds',
    () async {
      final repository = _TestRepository();
      final viewModel = ToyProfilesViewModel(repository);
      addTearDown(viewModel.dispose);
      await viewModel.load();

      final firstSave = viewModel.changeVoice(ToyVoice.calm);
      expect(viewModel.isSaving, isTrue);
      expect(viewModel.selectedProfile.voice, ToyVoice.soft);

      viewModel.selectProfile(1);
      expect(viewModel.selectedIndex, 0);
      expect(await viewModel.changeStyle(ConversationStyle.concise), isFalse);
      expect(repository.saveCalls, 1);

      repository.pendingSave.completeError(StateError('write interrupted'));
      expect(await firstSave, isFalse);
      expect(viewModel.isSaving, isFalse);
      expect(viewModel.selectedProfile.voice, ToyVoice.soft);

      expect(await viewModel.changeVoice(ToyVoice.calm), isTrue);
      expect(viewModel.selectedProfile.voice, ToyVoice.calm);
      expect(repository.profiles.last.voice, ToyVoice.bright);
    },
  );

  test(
    'command editor keeps a failed draft and saves reordered steps',
    () async {
      final original = demoProfiles.first.commands.single;
      final viewModel = CommandEditorViewModel(
        command: original,
        existingCommands: [original, demoProfiles.last.commands.single],
        onSave: (_) async => false,
      );
      addTearDown(viewModel.dispose);
      expect(viewModel.validatePhrase(original.phrase), isNull);
      expect(viewModel.validatePhrase('ПОТАНЦУЙ!'), isNotNull);

      final originalSecondStep = viewModel.steps[1];
      viewModel.moveStep(originalSecondStep, -1);
      viewModel.toggleAction(originalSecondStep, ToyAction.blink, false);
      expect(viewModel.firstEmptyStep, 0);
      expect(await viewModel.save('Новая фраза'), isNull);

      viewModel.toggleAction(originalSecondStep, ToyAction.blink, true);
      expect(await viewModel.save('Новая фраза'), isNull);
      expect(viewModel.steps.first, same(originalSecondStep));
      expect(viewModel.steps.first.actions, {ToyAction.blink});
      expect(viewModel.isSaving, isFalse);

      final reorderEditor = CommandEditorViewModel(
        command: original,
        existingCommands: [original],
        onSave: (_) async => true,
      );
      addTearDown(reorderEditor.dispose);
      reorderEditor.moveStep(reorderEditor.steps.last, -1);
      final saved = await reorderEditor.save('Новая фраза');
      expect(saved!.toJson(), {
        'phrase': 'Новая фраза',
        'steps': [
          ['blink'],
          ['dance', 'blink'],
        ],
      });
    },
  );

  testWidgets('demo reports both actions before advancing a step', (
    tester,
  ) async {
    final demo = CommandDemoViewModel(demoProfiles.first.commands.single);
    addTearDown(demo.dispose);
    final finished = demo.start();

    await tester.pump(const Duration(seconds: 1));
    expect(demo.stepIndex, 0);
    expect(demo.isActionComplete(ToyAction.blink), isTrue);
    expect(demo.isActionComplete(ToyAction.dance), isFalse);

    await tester.pump(const Duration(seconds: 2));
    expect(demo.stepIndex, 1);
    expect(demo.isActionComplete(ToyAction.blink), isFalse);

    await tester.pump(const Duration(seconds: 1));
    await finished;
    expect(demo.isComplete, isTrue);
  });

  test('repository reads the pre-refactor profile file', () async {
    final folder = await Directory.systemTemp.createTemp('esp32-toy-legacy-');
    addTearDown(() => folder.delete(recursive: true));
    await File(
      '${folder.path}${Platform.pathSeparator}toy_profiles_v1.json',
    ).writeAsString('''
[{
  "id": "demo-light",
  "name": "Свет",
  "voice": "soft",
  "style": "friendly",
  "commands": [{"phrase": "Мигни", "action": "blink"}],
  "preferred_transport": null
}]
''');
    final repository = LocalProfilesRepository(
      ProfileDatabase(directory: () async => folder),
    );
    final profile = (await repository.load()).single;
    expect(profile.voice, ToyVoice.soft);
    expect(profile.commands.single.steps, [
      [ToyAction.blink],
    ]);
  });
}
