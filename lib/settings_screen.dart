import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api_config.dart';
import 'chat_state.dart';
import 'json_utils.dart';
import 'settings_dropdowns_notifier.dart';
import 'settings_system_prompt_presets.dart';

String get _settingsUrl => '$kApiBase/settings';

String get _settingsOptionsUrl => '$kApiBase/settings/options';

const _prefTtsMuted = 'prefs_tts_muted';
const _prefAutoRead = 'prefs_auto_read_responses';

String _systemPromptDropdownLabel(String value) {
  if (value == kSettingsAddNew) return 'Add new…';
  if (kSystemPromptBuiltInTemplates.containsKey(value)) return value;
  final t = value.trim();
  if (t.length <= 80) return t;
  return '${t.substring(0, 77)}…';
}

/// AI persona, behavior toggles, temperature, and system prompt (GET/PUT `/settings`).
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _nameCtrl = TextEditingController();
  final _systemPromptCtrl = TextEditingController();
  final _roleCustomCtrl = TextEditingController();
  final _domainCustomCtrl = TextEditingController();
  final _toneCustomCtrl = TextEditingController();

  double _temperature = 0.7;
  int _expertiseLevel = 5;
  bool _strictMode = false;

  bool _ttsMuted = false;
  bool _autoReadResponses = true;

  bool _loading = true;
  String? _loadError;
  bool _saving = false;

  late List<String> _roleOptions;
  late List<String> _domainOptions;
  late List<String> _toneOptions;
  late List<String> _systemPromptOptions;

  /// Preserved on Save so persona edits do not reset chat mode (see `PUT /settings`).
  String _lastUsedMode = 'ultimate';

  @override
  void initState() {
    super.initState();
    _roleOptions = List<String>.from(kRolePresets);
    _domainOptions = List<String>.from(kDomainPresets);
    _toneOptions = List<String>.from(kTonePresets);
    _systemPromptOptions = List<String>.from(
      kSystemPromptBuiltInTemplates.keys,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_load());
      }
    });
  }

  List<String> _mergeSystemPromptDropdownValues(List<String> apiBodies) {
    final builtinVals = kSystemPromptBuiltInTemplates.values.toSet();
    final extras = <String>[];
    for (final b in apiBodies) {
      final bb = b.trim();
      if (bb.isEmpty) continue;
      if (!builtinVals.contains(bb) && !extras.contains(bb)) {
        extras.add(bb);
      }
    }
    return [
      ...kSystemPromptBuiltInTemplates.keys,
      ...extras,
    ];
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      if (mounted) {
        setState(() {
          _ttsMuted = prefs.getBool(_prefTtsMuted) ?? false;
          _autoReadResponses = prefs.getBool(_prefAutoRead) ?? true;
        });
      }

      final results = await Future.wait([
        http.get(Uri.parse(_settingsUrl)),
        http.get(Uri.parse(_settingsOptionsUrl)),
      ]);

      if (!mounted) {
        return;
      }

      var roles = List<String>.from(kRolePresets);
      var domains = List<String>.from(kDomainPresets);
      var tones = List<String>.from(kTonePresets);
      var systemPromptOpts = _mergeSystemPromptDropdownValues([]);

      final resOptions = results[1];
      if (resOptions.statusCode == 200) {
        final om = tryDecodeJsonObject(resOptions.body);
        if (om == null) {
          // Skip merging options; main settings may still load.
        } else {
          final r = om['roles'] as List<dynamic>?;
          final d = om['domains'] as List<dynamic>?;
          final c = om['characters'] as List<dynamic>?;
          final sp = om['system_prompt_bodies'] as List<dynamic>?;
          if (r != null) {
            roles = r.map((e) => '$e').toList();
          }
          if (d != null) {
            domains = d.map((e) => '$e').toList();
          }
          if (c != null) {
            tones = c.map((e) => '$e').toList();
          }
          if (sp != null) {
            systemPromptOpts = _mergeSystemPromptDropdownValues(
              sp.map((e) => '$e').toList(),
            );
          }
        }
      }

      setState(() {
        _roleOptions = roles;
        _domainOptions = domains;
        _toneOptions = tones;
        _systemPromptOptions = systemPromptOpts;
      });

      final res = results[0];
      if (res.statusCode == 200 && mounted) {
        final m = tryDecodeJsonObject(res.body);
        if (m == null) {
          context.read<ChatState>().markBackendDisconnected();
        } else {
          _nameCtrl.text = m['ai_name'] as String? ?? '';
          _systemPromptCtrl.text = m['system_prompt'] as String? ?? '';
          _temperature =
              (m['temperature'] as num?)?.toDouble().clamp(0.0, 2.0) ?? 0.7;
          _strictMode = m['strict_mode'] as bool? ?? false;
          _expertiseLevel =
              (m['expertise_level'] as num?)?.round().clamp(1, 10) ?? 5;
          _lastUsedMode = ChatState.normalizeMode(
            m['last_used_mode'] as String?,
          );

          final dd = context.read<SettingsDropdownsNotifier>();
          final role = m['ai_role'] as String? ?? kRolePresets.first;
          dd.applyRoleFromStored(role, _roleCustomCtrl, roles);
          final domain = m['ai_domain'] as String? ?? kDomainPresets.first;
          dd.applyDomainFromStored(domain, _domainCustomCtrl, domains);
          final tone = m['ai_character'] as String? ?? kTonePresets.first;
          dd.applyToneFromStored(tone, _toneCustomCtrl, tones);
          dd.applySystemPromptFromStored(
            _systemPromptCtrl.text,
            _systemPromptCtrl,
            systemPromptOpts,
          );
          context.read<ChatState>().applySettingsPayload(m);
        }
      } else if (mounted) {
        context.read<ChatState>().markBackendDisconnected();
      }
    } catch (e) {
      if (mounted) {
        _loadError = '$e';
        context.read<ChatState>().markBackendDisconnected();
      }
    } finally {
      if (mounted) {
        setState(() => _loading = false);
      }
    }
  }

  String _effectiveRole(SettingsDropdownsNotifier dd) {
    if (dd.roleChoice == kSettingsAddNew) {
      return _roleCustomCtrl.text.trim().isEmpty
          ? kRolePresets.first
          : _roleCustomCtrl.text.trim();
    }
    return dd.roleChoice;
  }

  String _effectiveDomain(SettingsDropdownsNotifier dd) {
    if (dd.domainChoice == kSettingsAddNew) {
      return _domainCustomCtrl.text.trim().isEmpty
          ? kDomainPresets.first
          : _domainCustomCtrl.text.trim();
    }
    return dd.domainChoice;
  }

  String _effectiveTone(SettingsDropdownsNotifier dd) {
    if (dd.toneChoice == kSettingsAddNew) {
      return _toneCustomCtrl.text.trim().isEmpty
          ? kTonePresets.first
          : _toneCustomCtrl.text.trim();
    }
    return dd.toneChoice;
  }

  Future<void> _save() async {
    final dd = context.read<SettingsDropdownsNotifier>();
    final prompt = _systemPromptCtrl.text.trim();
    if (prompt.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('System prompt cannot be empty'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    if (dd.roleChoice == kSettingsAddNew &&
        _roleCustomCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a custom role or pick an existing option'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    if (dd.domainChoice == kSettingsAddNew &&
        _domainCustomCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a custom domain or pick an existing option'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    if (dd.toneChoice == kSettingsAddNew &&
        _toneCustomCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a custom character/tone or pick an existing option'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    setState(() => _saving = true);
    try {
      final res = await http
          .put(
            Uri.parse(_settingsUrl),
            headers: {'Content-Type': 'application/json; charset=utf-8'},
            body: jsonEncode({
              'system_prompt': prompt,
              'ai_name': _nameCtrl.text.trim().isEmpty
                  ? 'Assistant'
                  : _nameCtrl.text.trim(),
              'ai_role': _effectiveRole(dd),
              'ai_domain': _effectiveDomain(dd),
              'ai_character': _effectiveTone(dd),
              'strict_mode': _strictMode,
              'expertise_level': _expertiseLevel,
              'temperature': _temperature,
              'last_used_mode': _lastUsedMode,
            }),
          )
          .timeout(const Duration(seconds: 30));
      if (!mounted) {
        return;
      }
      if (res.statusCode == 200) {
        final m = tryDecodeJsonObject(res.body);
        if (m != null) {
          context.read<ChatState>().applySettingsPayload(m);
        }
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Settings saved'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        Navigator.of(context).pop();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Save failed: ${res.statusCode} ${res.body}'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Save failed: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _systemPromptCtrl.dispose();
    _roleCustomCtrl.dispose();
    _domainCustomCtrl.dispose();
    _toneCustomCtrl.dispose();
    super.dispose();
  }

  Widget _sectionTitle(ThemeData theme, String text) {
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 8),
      child: Text(
        text,
        style: theme.textTheme.titleMedium?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
              children: [
                if (_loadError != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      'Could not load settings: $_loadError',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                _sectionTitle(theme, 'Voice'),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  secondary: Icon(
                    _ttsMuted
                        ? Icons.volume_off_outlined
                        : Icons.volume_up_outlined,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  title: const Text('AI voice'),
                  subtitle: const Text(
                    'When off, assistant replies are not read aloud.',
                  ),
                  value: !_ttsMuted,
                  onChanged: (enabled) async {
                    final muted = !enabled;
                    setState(() => _ttsMuted = muted);
                    final p = await SharedPreferences.getInstance();
                    await p.setBool(_prefTtsMuted, muted);
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  secondary: Icon(
                    Icons.record_voice_over_outlined,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  title: const Text('Auto-read'),
                  subtitle: const Text(
                    'Speak new assistant replies automatically.',
                  ),
                  value: _autoReadResponses,
                  onChanged: (v) async {
                    setState(() => _autoReadResponses = v);
                    final p = await SharedPreferences.getInstance();
                    await p.setBool(_prefAutoRead, v);
                  },
                ),
                _sectionTitle(theme, 'AI persona'),
                Tooltip(
                  message:
                      'The name your assistant uses for itself. It appears in the '
                      'first system message to the model alongside role and domain.',
                  child: TextField(
                    controller: _nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'AI name',
                      border: OutlineInputBorder(),
                      hintText: 'What you call your AI',
                    ),
                    textCapitalization: TextCapitalization.words,
                  ),
                ),
                const SizedBox(height: 16),
                Consumer<SettingsDropdownsNotifier>(
                  builder: (context, dd, _) {
                    final items = [..._roleOptions, kSettingsAddNew];
                    final v = items.contains(dd.roleChoice)
                        ? dd.roleChoice
                        : (_roleOptions.isNotEmpty
                            ? _roleOptions.first
                            : kSettingsAddNew);
                    return Tooltip(
                      message:
                          'Role is stored in SQLite and used in the persona system '
                          'message. Use + or Add new… for a one-off label; it is saved '
                          'to the server and appears in this list next time.',
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<String>(
                              value: v,
                              decoration: const InputDecoration(
                                labelText: 'Role',
                                border: OutlineInputBorder(),
                              ),
                              items: items
                                  .map(
                                    (e) => DropdownMenuItem(
                                      value: e,
                                      child: Text(
                                        e == kSettingsAddNew
                                            ? 'Add new…'
                                            : e,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (nv) {
                                if (nv == null) return;
                                dd.setRoleChoice(nv);
                                if (nv != kSettingsAddNew) {
                                  _roleCustomCtrl.clear();
                                }
                                setState(() {});
                              },
                            ),
                          ),
                          IconButton(
                            tooltip: 'Add custom role',
                            icon: const Icon(Icons.add),
                            onPressed: () {
                              dd.setRoleChoice(kSettingsAddNew);
                              setState(() {});
                            },
                          ),
                        ],
                      ),
                    );
                  },
                ),
                Selector<SettingsDropdownsNotifier, String>(
                  selector: (_, n) => n.roleChoice,
                  builder: (context, roleChoice, _) {
                    return Visibility(
                      visible: roleChoice == kSettingsAddNew,
                      maintainState: true,
                      maintainAnimation: true,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Tooltip(
                          message:
                              'Custom role text is written to the database on Save '
                              'and added to your option list.',
                          child: TextField(
                            controller: _roleCustomCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Custom role',
                              border: OutlineInputBorder(),
                            ),
                            textCapitalization: TextCapitalization.sentences,
                          ),
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 16),
                Consumer<SettingsDropdownsNotifier>(
                  builder: (context, dd, _) {
                    final items = [..._domainOptions, kSettingsAddNew];
                    final v = items.contains(dd.domainChoice)
                        ? dd.domainChoice
                        : (_domainOptions.isNotEmpty
                            ? _domainOptions.first
                            : kSettingsAddNew);
                    return Tooltip(
                      message:
                          'Domain / specialty is stored in SQLite for the persona '
                          'block. Use + or Add new… to enter a custom value.',
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<String>(
                              value: v,
                              decoration: const InputDecoration(
                                labelText: 'Domain',
                                border: OutlineInputBorder(),
                              ),
                              items: items
                                  .map(
                                    (e) => DropdownMenuItem(
                                      value: e,
                                      child: Text(
                                        e == kSettingsAddNew
                                            ? 'Add new…'
                                            : e,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (nv) {
                                if (nv == null) return;
                                dd.setDomainChoice(nv);
                                if (nv != kSettingsAddNew) {
                                  _domainCustomCtrl.clear();
                                }
                                setState(() {});
                              },
                            ),
                          ),
                          IconButton(
                            tooltip: 'Add custom domain',
                            icon: const Icon(Icons.add),
                            onPressed: () {
                              dd.setDomainChoice(kSettingsAddNew);
                              setState(() {});
                            },
                          ),
                        ],
                      ),
                    );
                  },
                ),
                Selector<SettingsDropdownsNotifier, String>(
                  selector: (_, n) => n.domainChoice,
                  builder: (context, domainChoice, _) {
                    return Visibility(
                      visible: domainChoice == kSettingsAddNew,
                      maintainState: true,
                      maintainAnimation: true,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Tooltip(
                          message:
                              'Custom domain is saved to the database on Save.',
                          child: TextField(
                            controller: _domainCustomCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Custom domain',
                              border: OutlineInputBorder(),
                            ),
                            textCapitalization: TextCapitalization.words,
                          ),
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 16),
                Consumer<SettingsDropdownsNotifier>(
                  builder: (context, dd, _) {
                    final items = [..._toneOptions, kSettingsAddNew];
                    final v = items.contains(dd.toneChoice)
                        ? dd.toneChoice
                        : (_toneOptions.isNotEmpty
                            ? _toneOptions.first
                            : kSettingsAddNew);
                    return Tooltip(
                      message:
                          'Character / tone is merged into the persona block. '
                          'Use + or Add new… for a custom voice.',
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<String>(
                              value: v,
                              decoration: const InputDecoration(
                                labelText: 'Character / tone',
                                border: OutlineInputBorder(),
                              ),
                              items: items
                                  .map(
                                    (e) => DropdownMenuItem(
                                      value: e,
                                      child: Text(
                                        e == kSettingsAddNew
                                            ? 'Add new…'
                                            : e,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (nv) {
                                if (nv == null) return;
                                dd.setToneChoice(nv);
                                if (nv != kSettingsAddNew) {
                                  _toneCustomCtrl.clear();
                                }
                                setState(() {});
                              },
                            ),
                          ),
                          IconButton(
                            tooltip: 'Add custom character / tone',
                            icon: const Icon(Icons.add),
                            onPressed: () {
                              dd.setToneChoice(kSettingsAddNew);
                              setState(() {});
                            },
                          ),
                        ],
                      ),
                    );
                  },
                ),
                Selector<SettingsDropdownsNotifier, String>(
                  selector: (_, n) => n.toneChoice,
                  builder: (context, toneChoice, _) {
                    return Visibility(
                      visible: toneChoice == kSettingsAddNew,
                      maintainState: true,
                      maintainAnimation: true,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 10),
                        child: Tooltip(
                          message:
                              'Custom tone is saved to the database on Save.',
                          child: TextField(
                            controller: _toneCustomCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Custom character / tone',
                              border: OutlineInputBorder(),
                            ),
                            maxLines: 2,
                          ),
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 20),
                Tooltip(
                  message:
                      'When on, the server adds an instruction to only use supplied '
                      'context (files, RAG, quoted material) and avoid speculation.',
                  child: SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Strict mode'),
                    subtitle: const Text(
                      'Only answer using provided context; do not guess.',
                    ),
                    value: _strictMode,
                    onChanged: (v) => setState(() => _strictMode = v),
                  ),
                ),
                const SizedBox(height: 8),
                Tooltip(
                  message:
                      '1 = approachable explanations; 10 = assume expert reader. '
                      'Scores above 8 add a server hint to use dense technical language '
                      'and skip beginner-level setup.',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        'Expertise level: $_expertiseLevel',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Slider(
                        value: _expertiseLevel.toDouble(),
                        min: 1,
                        max: 10,
                        divisions: 9,
                        label: '$_expertiseLevel',
                        onChanged: (v) => setState(
                          () => _expertiseLevel =
                              v.round().clamp(1, 10),
                        ),
                      ),
                      Text(
                        'Above 8: use advanced terminology and skip basic explanations.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Tooltip(
                  message:
                      'Sampling temperature sent to Ollama. Lower values favor '
                      'consistent, factual answers; higher values add creativity and '
                      'variation (may hallucinate more on edge cases).',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        'Temperature: ${_temperature.toStringAsFixed(2)}',
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Slider(
                        value: _temperature,
                        min: 0.05,
                        max: 1.5,
                        divisions: 29,
                        label: _temperature.toStringAsFixed(2),
                        onChanged: (v) =>
                            setState(() => _temperature = v),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                Divider(height: 1, color: theme.dividerColor),
                const SizedBox(height: 16),
                _sectionTitle(theme, 'System prompt'),
                Text(
                  'Additional instructions merged into the second system message '
                  '(with RAG context and mode).',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
                Consumer<SettingsDropdownsNotifier>(
                  builder: (context, dd, _) {
                    final items = [..._systemPromptOptions, kSettingsAddNew];
                    final v = items.contains(dd.systemPromptChoice)
                        ? dd.systemPromptChoice
                        : (_systemPromptOptions.isNotEmpty
                            ? _systemPromptOptions.first
                            : kSettingsAddNew);
                    return Tooltip(
                      message:
                          'Templates and saved prompts come from SQLite. Use + or '
                          'Add new… to edit a fully custom second system message.',
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<String>(
                              value: v,
                              decoration: const InputDecoration(
                                labelText: 'System prompt',
                                border: OutlineInputBorder(),
                              ),
                              isExpanded: true,
                              items: items
                                  .map(
                                    (e) => DropdownMenuItem(
                                      value: e,
                                      child: Text(
                                        _systemPromptDropdownLabel(e),
                                        overflow: TextOverflow.ellipsis,
                                        maxLines: 2,
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (nv) {
                                if (nv == null) {
                                  return;
                                }
                                dd.setSystemPromptChoice(nv);
                                if (nv == kSettingsAddNew) {
                                  setState(() {});
                                  return;
                                }
                                final template = kSystemPromptBuiltInTemplates[nv];
                                if (template != null) {
                                  _systemPromptCtrl.text = template;
                                } else {
                                  _systemPromptCtrl.text = nv;
                                }
                                setState(() {});
                              },
                            ),
                          ),
                          IconButton(
                            tooltip: 'Add custom system prompt',
                            icon: const Icon(Icons.add),
                            onPressed: () {
                              dd.setSystemPromptChoice(kSettingsAddNew);
                              setState(() {});
                            },
                          ),
                        ],
                      ),
                    );
                  },
                ),
                const SizedBox(height: 10),
                Selector<SettingsDropdownsNotifier, String>(
                  selector: (_, n) => n.systemPromptChoice,
                  builder: (context, systemPromptChoice, _) {
                    return Tooltip(
                      message:
                          'Extra instructions merged into the second system message '
                          '(after the persona block), together with retrieved memory '
                          'and mode hints. Choose Add new… to edit freely; presets '
                          'stay read-only until then.',
                      child: TextField(
                        controller: _systemPromptCtrl,
                        readOnly: systemPromptChoice != kSettingsAddNew,
                        maxLines: 10,
                        minLines: 4,
                        decoration: InputDecoration(
                          border: const OutlineInputBorder(),
                          alignLabelWithHint: true,
                          hintText: systemPromptChoice == kSettingsAddNew
                              ? 'Core instructions for every chat'
                              : 'Select Add new… to edit this text',
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 28),
                Tooltip(
                  message:
                      'Writes persona, toggles, temperature, and system prompt to the '
                      'server (PUT /settings). The chat screen uses them on the next message.',
                  child: FilledButton(
                    onPressed: _saving ? null : _save,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    child: _saving
                        ? const SizedBox(
                            height: 22,
                            width: 22,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Save settings'),
                  ),
                ),
              ],
            ),
    );
  }
}
