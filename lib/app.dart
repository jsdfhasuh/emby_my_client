import 'package:flutter/material.dart';

import 'photos/photo_viewing_delay_scope.dart';
import 'playback/cache/playback_cache_storage_scope.dart';
import 'playback/playback_diagnostics_test_overrides_scope.dart';
import 'playback/playback_settings_scope.dart';
import 'playback/subtitle_preferences_scope.dart';
import 'state/app_controller.dart';
import 'ui/accounts/server_accounts_screen.dart';
import 'ui/home_shell.dart';
import 'ui/home_shell_navigation.dart';
import 'ui/login_screen.dart';

class EmbyClientApp extends StatelessWidget {
  const EmbyClientApp({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => MaterialApp(
        // Every route captures its API. Retire the whole route tree when that
        // workspace changes, including automatic fallback after a 401 and
        // reauthentication to the same account with a new client.
        key: ObjectKey(controller.isSignedIn ? controller.api : null),
        title: 'Emby 客户端',
        debugShowCheckedModeBanner: false,
        themeMode: ThemeMode.dark,
        darkTheme: _darkTheme(),
        navigatorObservers: [homeShellRouteObserver],
        builder: (context, child) => PlaybackCacheStorageScope(
          storage: controller.playbackCacheStorage,
          child: PlaybackDiagnosticsTestOverridesScope(
            controller: controller.playbackDiagnosticsTestOverrides,
            child: PlaybackSettingsRepositoryScope(
              repository: controller.playbackSettingsRepository,
              child: SubtitlePreferencesRepositoryScope(
                repository: controller.subtitlePreferencesRepository,
                child: PhotoViewingDelayScope(
                  delay: controller
                      .libraryCategorySettings
                      .photoViewingDelay
                      .duration,
                  child: child ?? const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        ),
        home: ListenableBuilder(
          listenable: controller,
          builder: (context, _) {
            if (controller.isInitializing) return const _BootScreen();
            if (!controller.isSignedIn) {
              if (controller.hasServerAccounts) {
                return ServerAccountsScreen(
                  controller: controller,
                  rootMode: true,
                );
              }
              return LoginScreen(controller: controller);
            }
            return HomeShell(
              key: ValueKey(controller.api),
              controller: controller,
            );
          },
        ),
      ),
    );
  }
}

ThemeData _darkTheme() {
  const background = Color(0xFF0D1012);
  const surface = Color(0xFF171B1D);
  const primary = Color(0xFF55B948);
  const secondary = Color(0xFFE2A93B);
  final scheme =
      ColorScheme.fromSeed(
        seedColor: primary,
        brightness: Brightness.dark,
        surface: surface,
      ).copyWith(
        primary: primary,
        secondary: secondary,
        surface: surface,
        onSurface: const Color(0xFFF2F4F2),
        outline: const Color(0xFF3D4548),
      );

  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    scaffoldBackgroundColor: background,
    colorScheme: scheme,
    appBarTheme: const AppBarTheme(
      backgroundColor: background,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      centerTitle: false,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: const Color(0xFF121618),
      indicatorColor: primary.withValues(alpha: 0.18),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        return TextStyle(
          color: states.contains(WidgetState.selected)
              ? scheme.onSurface
              : const Color(0xFFA7AFB1),
          fontSize: 12,
          fontWeight: FontWeight.w600,
        );
      }),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: const Color(0xFF1A1F21),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: const BorderSide(color: Color(0xFF30373A)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: const BorderSide(color: primary, width: 1.5),
      ),
    ),
    cardTheme: const CardThemeData(
      color: surface,
      margin: EdgeInsets.zero,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(6)),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        textStyle: const TextStyle(fontWeight: FontWeight.w700),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
    ),
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
      side: const BorderSide(color: Color(0xFF384044)),
      backgroundColor: const Color(0xFF1B2023),
    ),
    dividerColor: const Color(0xFF252B2E),
  );
}

class _BootScreen extends StatelessWidget {
  const _BootScreen();

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      body: Center(
        child: SizedBox.square(
          dimension: 28,
          child: CircularProgressIndicator(strokeWidth: 2.5),
        ),
      ),
    );
  }
}
