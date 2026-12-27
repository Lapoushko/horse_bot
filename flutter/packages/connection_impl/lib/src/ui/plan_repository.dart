import 'dart:convert';

class ToyPlan {
  const ToyPlan(this.id, this.turn, this.steps, this.clipCount);
  final int id;
  final String turn;
  final List<List<String>> steps;
  final int clipCount;
}

class PlanRepository {
  const PlanRepository();
  String encode(ToyPlan plan) => jsonEncode({
    'id': plan.id,
    'turn': plan.turn,
    'steps': plan.steps,
    if (plan.clipCount > 0)
      'clips': [for (int i = 1; i <= plan.clipCount; i++) i],
  });
}
