import 'package:database/database.dart';
import 'package:profiles_api/profiles_api.dart';

import 'demo_profiles.dart';

class LocalProfilesRepository implements ToyProfilesRepository {
  const LocalProfilesRepository(this.database);

  final ProfileDatabase database;

  @override
  Future<List<ToyProfile>> load() async {
    final records = await database.readProfiles();
    if (records == null) return demoProfiles;

    final profiles = records.map(ToyProfile.fromJson).toList(growable: false);
    if (profiles.map((profile) => profile.id).toSet().length !=
        profiles.length) {
      throw const FormatException('Duplicate profile IDs');
    }
    return profiles;
  }

  @override
  Future<void> save(List<ToyProfile> profiles) => database.replaceProfiles([
    for (final profile in profiles) profile.toJson(),
  ]);
}
