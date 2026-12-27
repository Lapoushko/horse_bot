import 'package:flutter/material.dart';
import 'package:profiles_api/profiles_api.dart';

class ProfileSelector extends StatelessWidget {
  const ProfileSelector({
    super.key,
    required this.profiles,
    required this.selected,
    this.onSelected,
  });

  final List<ToyProfile> profiles;
  final int selected;
  final ValueChanged<int>? onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        gradient: const LinearGradient(
          colors: [Color(0xFF1F2852), Color(0xFF35447E)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Row(
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xFFB7EBE2),
                borderRadius: BorderRadius.circular(19),
              ),
              child: const Padding(
                padding: EdgeInsets.all(15),
                child: Icon(
                  Icons.smart_toy_outlined,
                  color: Color(0xFF213E4D),
                  size: 31,
                ),
              ),
            ),
            const SizedBox(width: 15),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Тестовый профиль',
                    style: TextStyle(color: Color(0xFFDCE4FF)),
                  ),
                  DropdownButtonHideUnderline(
                    child: DropdownButton<int>(
                      key: const Key('profile-selector'),
                      value: selected,
                      onChanged:
                          onSelected == null
                              ? null
                              : (index) => onSelected!(index!),
                      isExpanded: true,
                      iconEnabledColor: Colors.white,
                      dropdownColor: const Color(0xFF273668),
                      style: theme.textTheme.titleLarge?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                      ),
                      items: [
                        for (final (index, profile) in profiles.indexed)
                          DropdownMenuItem(
                            value: index,
                            child: Text(
                              profile.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                    ),
                  ),
                  Text(
                    profiles[selected].id,
                    style: const TextStyle(color: Color(0xFFDCE4FF)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
