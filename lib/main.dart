import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'chat_screen.dart';
import 'chat_state.dart';

void main() {
  runApp(const MyApp());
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
