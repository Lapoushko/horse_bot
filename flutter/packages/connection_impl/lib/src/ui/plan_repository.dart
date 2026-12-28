import 'dart:convert';

class ToyPlan {
  const ToyPlan(
    this.id,
    this.turn,
    this.steps,
    this.clipCount, {
    this.sites = const [],
  });
  final List<int> sites;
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
    if (plan.sites.isNotEmpty) 'sites': plan.sites,
    if (plan.clipCount > 0)
      'clips': [for (int i = 1; i <= plan.clipCount; i++) i],
  });
}
