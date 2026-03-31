import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'api_config.dart';

/// Shared chat UI state (thinking mode for POST /chat `mode` field).
/// Values: `flash`, `brain`, `ultimate` (backend normalizes casing).
/// [last_used_mode] is persisted in SQLite via `PATCH /settings/last-used-mode`.
/// [preparingMode] is true briefly after a mode change while the UI blocks send
/// and the backend runs `POST /warmup` to load the target model.
///
/// [displayAiName] is driven by `GET /settings` / `PUT /settings` (`ai_name`);
/// empty server values show [kDefaultAiDisplayName].
/// [backendConnected] is true after a successful settings fetch or save.
class ChatState extends ChangeNotifier {
  static const String kDefaultAiDisplayName = 'Lumina AI';

  /// Matches server default for a fresh DB (`ultimate`).
  String selectedMode = 'ultimate';

  /// Raw `ai_name` from the backend (trimmed for display via [displayAiName]).
  String _aiNameRaw = '';

  /// Set after `GET /settings` or `PUT /settings` succeeds.
  bool backendConnected = false;

  String get displayAiName {
    final t = _aiNameRaw.trim();
    return t.isEmpty ? kDefaultAiDisplayName : t;
  }

  /// True while showing "Preparing AI…" and holding send (see [_modeSwitchUiHold]).
  bool preparingMode = false;

  int _modeSwitchGeneration = 0;

  /// Block send / show status ~4s so large models can start loading (client-side UX).
  static const Duration _modeSwitchUiHold = Duration(seconds: 4);

  static String normalizeMode(String? raw) {
    final k = (raw ?? '').trim().toLowerCase();
    if (k == 'flash' || k == 'brain' || k == 'ultimate') {
      return k;
    }
    return 'ultimate';
  }

  /// Apply `GET /settings` without writing back (app startup / hydrate).
  void applyBackendMode(String? raw) {
    final n = normalizeMode(raw);
    if (selectedMode == n) {
      return;
    }
    selectedMode = n;
    notifyListeners();
  }

  /// Apply JSON from `GET /settings` or `PUT /settings` (updates mode, name, online).
  void applySettingsPayload(Map<String, dynamic> m) {
    applyBackendMode(m['last_used_mode'] as String?);
    final n = m['ai_name'];
    _aiNameRaw = n is String ? n : '';
    backendConnected = true;
    notifyListeners();
  }

  void markBackendDisconnected() {
    if (!backendConnected) {
      return;
    }
    backendConnected = false;
    notifyListeners();
  }

  /// User changed the toggle: update mode, show preparing state, persist + warmup.
  Future<void> selectModeForUser(String mode) async {
    final n = normalizeMode(mode);
    if (selectedMode == n) {
      return;
    }

    final gen = ++_modeSwitchGeneration;
    preparingMode = true;
    selectedMode = n;
    notifyListeners();

    unawaited(_persistModeAndWarmup(n));

    await Future<void>.delayed(_modeSwitchUiHold);
    if (_modeSwitchGeneration != gen) {
      return;
    }
    preparingMode = false;
    notifyListeners();
  }

  Future<void> _persistModeAndWarmup(String n) async {
    try {
      await http.patch(
        Uri.parse('$kApiBase/settings/last-used-mode'),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
        body: jsonEncode({'last_used_mode': n}),
      );
    } catch (_) {}
    try {
      await http
          .post(
            Uri.parse('$kApiBase/warmup'),
            headers: {'Content-Type': 'application/json; charset=utf-8'},
            body: jsonEncode({'mode': n}),
          )
          .timeout(const Duration(minutes: 3));
    } catch (_) {}
  }
}
