import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

class ProfileDatabase {
  const ProfileDatabase({this.directory = getApplicationSupportDirectory});

  final Future<Directory> Function() directory;

  Future<File> _snapshotFile() async {
    final folder = await directory();
    return File('${folder.path}${Platform.pathSeparator}toy_profiles_v1.json');
  }

  Future<File> _serverAddressFile() async {
    final folder = await directory();
    // Version 0.1 starts with the published gateway on existing installs.
    return File('${folder.path}${Platform.pathSeparator}toy_server_url_v2.txt');
  }

  Future<String?> readServerAddress() async {
    final file = await _serverAddressFile();
    if (!await file.exists()) return null;
    return file.readAsString();
  }

  Future<void> saveServerAddress(String address) async {
    final file = await _serverAddressFile();
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(address, flush: true);
    await temporary.rename(file.path);
  }

  Future<List<Map<String, dynamic>>?> readProfiles() async {
    final file = await _snapshotFile();
    if (!await file.exists()) return null;

    final data = jsonDecode(await file.readAsString());
    if (data is! List || data.isEmpty) {
      throw const FormatException('Expected a non-empty profile list');
    }
    return [
      for (final entry in data)
        if (entry is Map<String, dynamic>)
          entry
        else
          throw const FormatException('Expected a profile object'),
    ];
  }

  Future<void> replaceProfiles(List<Map<String, dynamic>> records) async {
    final file = await _snapshotFile();
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(jsonEncode(records), flush: true);
    await temporary.rename(file.path);
  }
}
