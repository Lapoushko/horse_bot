import 'package:flutter/material.dart';

enum ToySection {
  settings('Профиль', 'Настройки игрушки', Icons.tune_rounded),
  commands('Команды', 'Мои команды', Icons.account_tree_outlined),
  connection('Связь', 'Подключение', Icons.sensors_outlined);

  const ToySection(this.label, this.title, this.icon);
  final String label;
  final String title;
  final IconData icon;
}

class ToyNavigationBar extends StatelessWidget {
  const ToyNavigationBar({
    super.key,
    required this.section,
    required this.onSelected,
  });

  final ToySection section;
  final ValueChanged<ToySection> onSelected;

  @override
  Widget build(BuildContext context) => NavigationBar(
    selectedIndex: section.index,
    onDestinationSelected: (index) => onSelected(ToySection.values[index]),
    destinations: [
      for (final section in ToySection.values)
        NavigationDestination(icon: Icon(section.icon), label: section.label),
    ],
  );
}
