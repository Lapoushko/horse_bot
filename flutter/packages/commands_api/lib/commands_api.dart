enum ToyAction {
  dance('Танцевать', Duration(seconds: 3)),
  blink('Мигать огнями', Duration(seconds: 1));

  const ToyAction(this.label, this.demoDuration);

  final String label;
  final Duration demoDuration;
}

final _phraseWords = RegExp(r'[\p{L}\p{N}]+', unicode: true);

String normalizePhrase(String phrase) => _phraseWords
    .allMatches(phrase.toLowerCase().replaceAll('ё', 'е'))
    .map((match) => match[0]!)
    .join(' ');

class ToyCommand {
  ToyCommand({required String phrase, required List<List<ToyAction>> steps})
    : phrase = phrase.trim(),
      steps = List.unmodifiable(steps.map(List<ToyAction>.unmodifiable)) {
    if (!isValidPhrase(phrase)) {
      throw ArgumentError.value(phrase, 'phrase', 'Invalid command phrase');
    }
    if (!isValidSteps(this.steps)) {
      throw ArgumentError.value(steps, 'steps', 'Invalid command steps');
    }
  }

  static const maxPhraseLength = 100;

  final String phrase;
  final List<List<ToyAction>> steps;

  static bool isValidPhrase(String phrase) =>
      phrase.runes.length <= maxPhraseLength &&
      normalizePhrase(phrase).isNotEmpty;

  static bool isValidSteps(List<List<ToyAction>> steps) =>
      steps.isNotEmpty &&
      steps.every(
        (step) => step.isNotEmpty && step.toSet().length == step.length,
      );

  factory ToyCommand.fromJson(Map<String, dynamic> json) {
    final phrase = json['phrase'];
    final steps =
        json.containsKey('steps')
            ? json['steps']
            : [
              [json['action']],
            ];
    if (phrase is! String || steps is! List) {
      throw const FormatException('Invalid command');
    }

    final parsedSteps =
        steps.map((step) {
          if (step is! List) {
            throw const FormatException('Invalid command step');
          }
          return step.map(_actionFromJson).toList();
        }).toList();

    try {
      return ToyCommand(phrase: phrase, steps: parsedSteps);
    } on ArgumentError {
      throw const FormatException('Invalid command');
    }
  }

  Map<String, dynamic> toJson() => {
    'phrase': phrase,
    'steps': [
      for (final step in steps) [for (final action in step) action.name],
    ],
  };
}

typedef ToyActionExecutor = Future<void> Function(ToyAction action);

ToyAction _actionFromJson(Object? id) {
  for (final action in ToyAction.values) {
    if (action.name == id) return action;
  }
  throw FormatException('Unknown toy action', id);
}
