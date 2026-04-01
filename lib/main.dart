import 'dart:async';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'chat_screen.dart';
import 'chat_state.dart';

bool get _isWindowsDesktop =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

/// Flutter on Windows occasionally delivers a duplicate [KeyDownEvent] (stuck modifier /
/// focus glitches). The assertion is noisy in debug but does not indicate an app logic bug.
bool _isBenignWindowsKeyboardGlitch(FlutterErrorDetails details) {
  if (!_isWindowsDesktop) {
    return false;
  }
  final s = details.exceptionAsString();
  return s.contains('KeyDownEvent is dispatched') &&
      s.contains('physical key is already pressed');
}

void main() {
  runZonedGuarded(
    () {
      // Must run in the same zone as [runApp] (see [BindingBase.debugCheckZone]).
      WidgetsFlutterBinding.ensureInitialized();

      if (_isWindowsDesktop) {
        final prev = FlutterError.onError;
        FlutterError.onError = (FlutterErrorDetails details) {
          if (_isBenignWindowsKeyboardGlitch(details)) {
            return;
          }
          if (prev != null) {
            prev(details);
          } else {
            FlutterError.presentError(details);
          }
        };
      }

      runApp(const MyApp());
    },
    (Object error, StackTrace stack) {
      if (_isWindowsDesktop && error is FormatException) {
        final m = error.message.toLowerCase();
        if (m.contains('empty') || m.contains('unexpected end')) {
          return;
        }
      }
      FlutterError.dumpErrorToConsole(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'Zoned',
        ),
      );
    },
  );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  static const Color _shell = Color(0xFF171717);
  static const Color _surfaceRaised = Color(0xFF1E1E1E);

  static final ColorScheme _darkScheme = ColorScheme.fromSeed(
    seedColor: const Color(0xFF10A37F),
    brightness: Brightness.dark,
    surface: _surfaceRaised,
  );

  static ThemeData get _darkTheme => ThemeData(
        useMaterial3: true,
        colorScheme: _darkScheme,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: _shell,
        drawerTheme: const DrawerThemeData(
          backgroundColor: _shell,
          surfaceTintColor: Colors.transparent,
        ),
        appBarTheme: AppBarTheme(
          backgroundColor: _shell,
          foregroundColor: _darkScheme.onSurface,
          elevation: 0,
          scrolledUnderElevation: 0.5,
        ),
        dividerTheme: DividerThemeData(
          color: Colors.white.withValues(alpha: 0.08),
          thickness: 1,
        ),
      );

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider(
      create: (_) => ChatState(),
      child: MaterialApp(
        title: 'AI Chat',
        debugShowCheckedModeBanner: false,
        themeMode: ThemeMode.dark,
        theme: _darkTheme,
        darkTheme: _darkTheme,
        home: const ChatScreen(),
      ),
    );
  }
}
