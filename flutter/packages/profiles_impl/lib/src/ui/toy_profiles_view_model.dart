import 'package:commands_api/commands_api.dart';
import 'package:connection_api/connection_api.dart';
import 'package:flutter/foundation.dart';
import 'package:profiles_api/profiles_api.dart';

import '../domain/update_profile_command.dart';

enum ProfilesLoadState { loading, ready, failed }

class ToyProfilesViewModel extends ChangeNotifier {
  ToyProfilesViewModel(this._repository);

  final ToyProfilesRepository _repository;
  List<ToyProfile> _profiles = const [];
  ProfilesLoadState _loadState = ProfilesLoadState.loading;
  int _selectedIndex = 0;
  bool _isSaving = false;
  bool _disposed = false;

  List<ToyProfile> get profiles => _profiles;
  ProfilesLoadState get loadState => _loadState;
  int get selectedIndex => _selectedIndex;
  ToyProfile get selectedProfile => _profiles[_selectedIndex];
  bool get isSaving => _isSaving;

  Future<void> load() async {
    _loadState = ProfilesLoadState.loading;
    notifyListeners();
    try {
      final profiles = await _repository.load();
      if (_disposed) return;
      if (profiles.isEmpty) throw StateError('Expected at least one profile');
      _profiles = List.unmodifiable(profiles);
      if (_selectedIndex >= _profiles.length) _selectedIndex = 0;
      _loadState = ProfilesLoadState.ready;
    } catch (error, stack) {
      debugPrint('Profile load failed: $error\n$stack');
      _loadState = ProfilesLoadState.failed;
    }
    if (!_disposed) notifyListeners();
  }

  void selectProfile(int index) {
    if (_isSaving || index == _selectedIndex) return;
    if (index < 0 || index >= _profiles.length) return;
    _selectedIndex = index;
    notifyListeners();
  }

  Future<bool> changeSystemVoice(String voice) =>
      _saveProfile(selectedProfile.copyWith(systemVoice: voice));

  Future<bool> changeVoice(ToyVoice voice) =>
      _saveProfile(selectedProfile.copyWith(voice: voice));

  Future<bool> changeStyle(ConversationStyle style) =>
      _saveProfile(selectedProfile.copyWith(style: style));

  Future<bool> changeTransport(ToyTransport transport) =>
      _saveProfile(selectedProfile.copyWith(preferredTransport: transport));

  Future<bool> bindBluetooth(ToyBleDevice device) =>
      _saveProfile(selectedProfile.copyWith(bluetoothDevice: device));

  Future<bool> deleteCommand(String profileId, ToyCommand command) {
    final profile = selectedProfile;
    if (profile.id != profileId || !profile.commands.contains(command)) {
      return Future.value(false);
    }
    return _saveProfile(
      profile.copyWith(commands: [...profile.commands]..remove(command)),
    );
  }

  Future<bool> saveCommand(
    String profileId,
    ToyCommand command, {
    ToyCommand? original,
  }) async {
    final index = _profiles.indexWhere((profile) => profile.id == profileId);
    if (index == -1) return false;

    final profile = _profiles[index];
    final commands = updateProfileCommand(
      profile.commands,
      command,
      original: original,
    );
    if (commands == null) return false;
    return _saveProfile(profile.copyWith(commands: commands));
  }

  Future<bool> _saveProfile(ToyProfile updated) async {
    if (_isSaving || _disposed) return false;
    final next = [
      for (final profile in _profiles)
        profile.id == updated.id ? updated : profile,
    ];
    _isSaving = true;
    notifyListeners();
    try {
      await _repository.save(next);
      _profiles = List.unmodifiable(next);
      return true;
    } catch (error, stack) {
      debugPrint('Profile save failed: $error\n$stack');
      return false;
    } finally {
      _isSaving = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
