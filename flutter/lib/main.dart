import 'package:connection_impl/connection_impl.dart';
import 'package:database/database.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:profiles_api/profiles_api.dart';
import 'package:profiles_impl/profiles_impl.dart';

import 'phrase_resolver.dart';
import 'toy_home.dart';

void main() => runApp(const ToyApp());

class ToyApp extends StatelessWidget {
  const ToyApp({
    super.key,
    this.serverStorage = const ProfileDatabase(),
    this.requestPhrase = CloudPhraseResolver.resolve,
    this.signIn = CloudPhraseResolver.signIn,
    this.createBle = BleConnectionViewModel.new,
    this.repository = const LocalProfilesRepository(ProfileDatabase()),
  });

  final ToyProfilesRepository repository;
  final ProfileDatabase serverStorage;
  final PhraseRequest requestPhrase;
  final CloudLogin signIn;
  final BleConnectionViewModel Function() createBle;

  @override
  Widget build(BuildContext context) {
    final colors = ColorScheme.fromSeed(seedColor: const Color(0xFF4758B8));
    return MaterialApp(
      title: 'Игрушка ESP32',
      debugShowCheckedModeBanner: false,
      locale: const Locale('ru'),
      supportedLocales: const [Locale('ru')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: ThemeData(
        colorScheme: colors,
        scaffoldBackgroundColor: const Color(0xFFF6F7FC),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFFF6F7FC),
          surfaceTintColor: Colors.transparent,
          scrolledUnderElevation: 0,
        ),
        navigationBarTheme: NavigationBarThemeData(
          backgroundColor: colors.surface,
          indicatorColor: colors.secondaryContainer,
        ),
      ),
      home: ToyHome(
        repository: repository,
        serverStorage: serverStorage,
        requestPhrase: requestPhrase,
        signIn: signIn,
        createBle: createBle,
      ),
    );
  }
}
