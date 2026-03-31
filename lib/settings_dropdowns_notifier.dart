import 'package:flutter/widgets.dart';

import 'settings_system_prompt_presets.dart';

/// Sentinel dropdown value: show the "enter custom" field (not sent to the API).
const String kSettingsAddNew = '__add_new__';

/// Built-in presets (aligned with Tech / Business / Creative). Custom values
/// come from `GET /settings/options` (SQLite `custom_options`).
const List<String> kRolePresets = [
  'Full-Stack Engineer',
  'Business Strategist',
  'Script Writer',
];

const List<String> kDomainPresets = [
  'Flutter/FastAPI',
  'Market Research',
  'Content Marketing',
];

const List<String> kTonePresets = [
  'No-nonsense/Direct',
  'Persuasive/Polished',
  'Imaginative/Flowery',
];

/// Provider-driven dropdown selections; [kSettingsAddNew] reveals custom TextFields.
class SettingsDropdownsNotifier extends ChangeNotifier {
  SettingsDropdownsNotifier({
    String? roleChoice,
    String? domainChoice,
    String? toneChoice,
    String? systemPromptChoice,
  })  : _roleChoice = roleChoice ?? kRolePresets.first,
        _domainChoice = domainChoice ?? kDomainPresets.first,
        _toneChoice = toneChoice ?? kTonePresets.first,
        _systemPromptChoice = systemPromptChoice ??
            kSystemPromptBuiltInTemplates.keys.first;

  String _roleChoice;
  String _domainChoice;
  String _toneChoice;
  String _systemPromptChoice;

  String get roleChoice => _roleChoice;
  String get domainChoice => _domainChoice;
  String get toneChoice => _toneChoice;
  String get systemPromptChoice => _systemPromptChoice;

  void setRoleChoice(String value) {
    if (_roleChoice == value) return;
    _roleChoice = value;
    notifyListeners();
  }

  void setDomainChoice(String value) {
    if (_domainChoice == value) return;
    _domainChoice = value;
    notifyListeners();
  }

  void setToneChoice(String value) {
    if (_toneChoice == value) return;
    _toneChoice = value;
    notifyListeners();
  }

  void setSystemPromptChoice(String value) {
    if (_systemPromptChoice == value) return;
    _systemPromptChoice = value;
    notifyListeners();
  }

  /// [mergedOptions] are real values only (no [kSettingsAddNew]), from API + current from DB.
  void applyRoleFromStored(
    String stored,
    TextEditingController customCtrl,
    List<String> mergedOptions,
  ) {
    _applyStringPresetFromStored(
      stored,
      customCtrl,
      mergedOptions,
      setRoleChoice,
    );
  }

  void applyDomainFromStored(
    String stored,
    TextEditingController customCtrl,
    List<String> mergedOptions,
  ) {
    _applyStringPresetFromStored(
      stored,
      customCtrl,
      mergedOptions,
      setDomainChoice,
    );
  }

  void applyToneFromStored(
    String stored,
    TextEditingController customCtrl,
    List<String> mergedOptions,
  ) {
    _applyStringPresetFromStored(
      stored,
      customCtrl,
      mergedOptions,
      setToneChoice,
    );
  }

  void _applyStringPresetFromStored(
    String stored,
    TextEditingController customCtrl,
    List<String> mergedOptions,
    void Function(String) setChoice,
  ) {
    final s = stored.trim();
    final ordered = List<String>.from(mergedOptions);
    if (s.isNotEmpty && !ordered.contains(s)) {
      ordered.insert(0, s);
    }
    final pickableOrdered =
        ordered.where((x) => x != kSettingsAddNew).toList(growable: false);
    if (pickableOrdered.isEmpty) {
      setChoice(kSettingsAddNew);
      customCtrl.clear();
      return;
    }
    if (s.isEmpty) {
      setChoice(pickableOrdered.first);
      customCtrl.clear();
      return;
    }
    if (ordered.contains(stored)) {
      setChoice(stored);
      customCtrl.clear();
      return;
    }
    if (ordered.contains(s)) {
      setChoice(s);
      customCtrl.clear();
      return;
    }
    setChoice(pickableOrdered.first);
    customCtrl.clear();
  }

  /// [mergedOptions]: template keys, then custom bodies (from API options).
  void applySystemPromptFromStored(
    String serverText,
    TextEditingController bodyCtrl,
    List<String> mergedOptions,
  ) {
    final t = serverText.trim();
    void useFirstTemplate() {
      final e = kSystemPromptBuiltInTemplates.entries.first;
      setSystemPromptChoice(e.key);
      bodyCtrl.text = e.value;
    }

    if (t.isEmpty) {
      useFirstTemplate();
      return;
    }
    if (t == kLegacyServerDefaultSystemPrompt.trim()) {
      useFirstTemplate();
      return;
    }
    for (final e in kSystemPromptBuiltInTemplates.entries) {
      if (e.value.trim() == t) {
        setSystemPromptChoice(e.key);
        bodyCtrl.text = e.value;
        return;
      }
    }

    for (final opt in mergedOptions) {
      if (kSystemPromptBuiltInTemplates.containsKey(opt)) {
        continue;
      }
      if (opt == t) {
        setSystemPromptChoice(opt);
        bodyCtrl.text = t;
        return;
      }
    }

    setSystemPromptChoice(kSettingsAddNew);
    bodyCtrl.text = serverText;
  }
}
