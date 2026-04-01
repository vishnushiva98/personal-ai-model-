import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:provider/provider.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

import 'api_config.dart';
import 'api_dio.dart';
import 'json_utils.dart';
import 'app_sidebar.dart';
import 'assistant_markdown.dart';
import 'chat_models.dart';
import 'chat_state.dart';
import 'message_bubble.dart';
import 'settings_dropdowns_notifier.dart';
import 'settings_screen.dart';

const _prefTtsMuted = 'prefs_tts_muted';
const _prefAutoRead = 'prefs_auto_read_responses';

String get _settingsUrl => '$kApiBase/settings';
String get _foldersUrl => '$kApiBase/folders';
String get _uploadUrl => '$kApiBase/upload';
String _sessionUrl(int id) => '$kApiBase/sessions/$id';
String _sessionMessagesUrl(int id) => '$kApiBase/sessions/$id/messages';
String _sessionMoveUrl(int id) => '$kApiBase/sessions/$id/move';

String _uploadsPublicUrl(String filename) =>
    '$kApiBase/uploads/${Uri.encodeComponent(filename)}';

String? _absoluteApiUrl(String? pathOrUrl) {
  if (pathOrUrl == null || pathOrUrl.isEmpty) {
    return null;
  }
  final s = pathOrUrl.trim();
  if (s.startsWith('http://') || s.startsWith('https://')) {
    return s;
  }
  if (s.startsWith('/')) {
    return '$kApiBase$s';
  }
  return '$kApiBase/$s';
}

/// First markdown image `![](url)` in [content], or null.
String? _firstMarkdownImageUrl(String content) {
  final m = RegExp(r'!\[[^\]]*\]\(([^)]+)\)').firstMatch(content);
  return m?.group(1)?.trim();
}

(MessageType messageType, String? imageUrl) _inferAssistantVisualFromHistory(
  String role,
  String content,
) {
  if (role != 'assistant') {
    return (MessageType.text, null);
  }
  final raw = _firstMarkdownImageUrl(content);
  if (raw == null || raw.isEmpty) {
    return (MessageType.text, null);
  }
  return (MessageType.image, _absoluteApiUrl(raw));
}

(MessageType messageType, String? imageUrl) _parseChatResponseVisual(
  Map<String, dynamic> map,
) {
  final topType = map['type'] as String?;
  final topUrl = map['url'] as String?;
  if (topType == 'image' && topUrl != null && topUrl.isNotEmpty) {
    return (MessageType.image, _absoluteApiUrl(topUrl));
  }
  final raw = map['image'];
  if (raw is! Map) {
    return (MessageType.text, null);
  }
  final t = raw['type'] as String?;
  final u = raw['url'] as String?;
  if (t != 'image' || u == null || u.isEmpty) {
    return (MessageType.text, null);
  }
  return (MessageType.image, _absoluteApiUrl(u));
}

bool _filenameLooksLikeImage(String name) {
  final lower = name.toLowerCase();
  return lower.endsWith('.png') ||
      lower.endsWith('.jpg') ||
      lower.endsWith('.jpeg') ||
      lower.endsWith('.gif') ||
      lower.endsWith('.webp') ||
      lower.endsWith('.bmp');
}

bool _filenameLooksLikeTextContext(String name) {
  final lower = name.toLowerCase();
  return lower.endsWith('.txt') ||
      lower.endsWith('.py') ||
      lower.endsWith('.csv');
}

IconData _attachmentIconForFilename(String name) {
  final lower = name.toLowerCase();
  if (_filenameLooksLikeImage(lower)) {
    return Icons.image_outlined;
  }
  if (lower.endsWith('.pdf')) {
    return Icons.picture_as_pdf;
  }
  if (_filenameLooksLikeTextContext(lower)) {
    return Icons.article_outlined;
  }
  return Icons.attach_file;
}

bool _promptContainsDrawForImageWorker(String prompt) {
  return prompt.toLowerCase().contains('draw');
}

String _defaultAttachmentBubbleText(String filename) {
  if (_filenameLooksLikeImage(filename)) {
    return 'Describe this image.';
  }
  final lower = filename.toLowerCase();
  if (lower.endsWith('.pdf')) {
    return "I've attached a PDF — please help with it.";
  }
  if (_filenameLooksLikeTextContext(filename)) {
    return 'Use the attached file as context.';
  }
  return 'See attached file.';
}

/// Collects dropped file paths (no extension filter). Directories are expanded to their files.
List<String> _collectFilePathsFromDrop(DropItem item) {
  if (item is DropItemDirectory) {
    return item.children.expand(_collectFilePathsFromDrop).toList();
  }
  final p = item.path;
  if (p.isEmpty) {
    return [];
  }
  try {
    if (!FileSystemEntity.isFileSync(p)) {
      return [];
    }
  } catch (_) {
    return [];
  }
  return [p];
}

class _PendingAttachmentSlot {
  _PendingAttachmentSlot({
    required this.id,
    required this.localFile,
    required this.displayName,
  });

  final int id;
  final File localFile;
  final String displayName;
  String? serverFilename;
  bool uploading = true;

  bool get isReady =>
      !uploading &&
      serverFilename != null &&
      serverFilename!.isNotEmpty;
}

String _plainTextForAssistantSpeech(String text) {
  var s = assistantMarkdownBodyForSpeech(text);
  s = s.replaceAll(RegExp(r'```[\s\S]*?```'), ' ');
  s = s.replaceAll(RegExp(r'`([^`]+)`'), r'$1');
  s = s.replaceAll(RegExp(r'\[([^\]]+)\]\([^)]*\)'), r'$1');
  s = s.replaceAll(RegExp(r'[*_#~]+'), ' ');
  s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return s;
}

String _perfCaptionLabel(String? mode) {
  if (mode == null || mode.isEmpty) {
    return '';
  }
  final k = mode.toLowerCase();
  if (k == 'flash') return 'Flash';
  if (k == 'brain') return 'Brain';
  if (k == 'ultimate') return 'Ultimate';
  if (k == 'artist') return 'Artist';
  return mode;
}

/// Emoji aligned with thinking-mode chips in the composer.
String _thinkingModeEmoji(String? mode) {
  switch ((mode ?? '').toLowerCase()) {
    case 'flash':
      return '⚡';
    case 'ultimate':
      return '💎';
    case 'brain':
      return '🧠';
    case 'artist':
      return '🎨';
    default:
      return '🧠';
  }
}

String _formatGenerationDurationSeconds(double? sec) {
  if (sec == null) {
    return '';
  }
  if (sec >= 100) {
    return '${sec.toStringAsFixed(0)}s';
  }
  return '${sec.toStringAsFixed(1)}s';
}

/// e.g. `⚡ Flash • 1.2s` — empty if no metadata.
String _aiBubblePerfLine(ChatMessage m) {
  final modeLabel = (m.usedMode != null && m.usedMode!.isNotEmpty)
      ? '${_thinkingModeEmoji(m.usedMode)} ${_perfCaptionLabel(m.usedMode)}'
      : '';
  final dur = _formatGenerationDurationSeconds(m.generationSeconds);
  if (modeLabel.isEmpty && dur.isEmpty) {
    return '';
  }
  if (modeLabel.isEmpty) {
    return dur;
  }
  if (dur.isEmpty) {
    return modeLabel;
  }
  return '$modeLabel • $dur';
}

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with TickerProviderStateMixin {
  final TextEditingController _textController = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _scrollController = ScrollController();
  static final CopyableCodeBlockBuilder _kCopyablePreBuilder =
      CopyableCodeBlockBuilder();

  /// When true, long replies will not force-scroll the list (user scrolled up).
  bool _userScrolledAwayFromBottom = false;
  static const double _kScrollPinPixels = 100;
  Timer? _generationScrollTicker;
  final List<ChatMessage> _messages = [];
  final List<Folder> _folders = [];
  final List<Session> _unfiledSessions = [];
  bool _sending = false;
  bool _sessionsLoading = false;
  bool _loadingHistory = false;
  int? _currentSessionId;

  /// Target folder for the next **new** chat (`POST /chat` without `session_id`).
  /// `null` means Recents (unfiled). Mirrors sidebar "active" highlight.
  int? _selectedFolderId;

  bool _desktopSidebarExpanded = true;

  final FlutterTts _tts = FlutterTts();
  final SpeechToText _speech = SpeechToText();
  bool _speechAvailable = false;
  bool _speechListening = false;
  String _lastRecognizedWords = '';
  /// When true, [result.finalResult] already pushed text and triggered [_send]; release should not duplicate.
  bool _speechHandledFinalSend = false;
  bool _ttsMuted = false;
  bool _autoReadResponses = true;

  late final AnimationController _micPulseController;

  final List<_PendingAttachmentSlot> _pendingAttachments = [];
  int _pendingAttachmentNextId = 0;
  bool _fileDragHighlight = false;

  bool get _pendingSlotsUploading =>
      _pendingAttachments.any((e) => e.uploading);

  /// While a draw- or Artist-mode image placeholder is the last bubble, skip the extra typing row.
  bool get _suppressTypingForImagePlaceholder =>
      _messages.isNotEmpty &&
      !_messages.last.isUser &&
      _messages.last.isGenerating &&
      (_messages.last.pendingImageWorker || _messages.last.pendingArtistMode);

  bool get _dropTargetEnabled =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS);

  @override
  void initState() {
    super.initState();
    _micPulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    fetchFolders();
    unawaited(_initVoiceServices());
    unawaited(_loadVoicePreferences());
    _scrollController.addListener(_onChatScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_hydrateSettingsFromBackend());
    });
  }

  void _onChatScroll() {
    if (!_scrollController.hasClients) {
      return;
    }
    final pos = _scrollController.position;
    if (!pos.hasViewportDimension || !pos.hasContentDimensions) {
      return;
    }
    final dist = pos.maxScrollExtent - pos.pixels;
    if (dist > _kScrollPinPixels) {
      if (!_userScrolledAwayFromBottom) {
        setState(() => _userScrolledAwayFromBottom = true);
      }
    } else if (dist < 28) {
      if (_userScrolledAwayFromBottom) {
        setState(() => _userScrolledAwayFromBottom = false);
      }
    }
  }

  void _resetScrollFollowThenJumpBottom() {
    setState(() => _userScrolledAwayFromBottom = false);
    _scrollToBottom();
  }

  void _maybeScrollToBottom() {
    if (_userScrolledAwayFromBottom) {
      return;
    }
    _scrollToBottom();
  }

  void _startGenerationScrollTicker() {
    _generationScrollTicker?.cancel();
    _generationScrollTicker =
        Timer.periodic(const Duration(milliseconds: 420), (_) {
      if (!mounted) {
        _generationScrollTicker?.cancel();
        _generationScrollTicker = null;
        return;
      }
      if (!_sending) {
        _generationScrollTicker?.cancel();
        _generationScrollTicker = null;
        return;
      }
      _maybeScrollToBottom();
    });
  }

  Future<void> _hydrateSettingsFromBackend() async {
    final chat = context.read<ChatState>();
    try {
      final res = await http.get(Uri.parse(_settingsUrl));
      if (!mounted) {
        return;
      }
      if (res.statusCode != 200) {
        chat.markBackendDisconnected();
        return;
      }
      final m = tryDecodeJsonObject(res.body);
      if (!mounted) {
        return;
      }
      if (m == null) {
        chat.markBackendDisconnected();
        return;
      }
      chat.applySettingsPayload(m);
    } catch (_) {
      if (mounted) {
        chat.markBackendDisconnected();
      }
    }
  }

  @override
  void dispose() {
    _generationScrollTicker?.cancel();
    _scrollController.removeListener(_onChatScroll);
    _micPulseController.dispose();
    unawaited(_speech.stop());
    unawaited(_tts.stop());
    _textController.dispose();
    _inputFocus.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadVoicePreferences() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _ttsMuted = p.getBool(_prefTtsMuted) ?? false;
      _autoReadResponses = p.getBool(_prefAutoRead) ?? true;
    });
  }

  Future<void> _persistTtsMuted() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool(_prefTtsMuted, _ttsMuted);
  }

  Future<void> _persistAutoRead() async {
    final p = await SharedPreferences.getInstance();
    await p.setBool(_prefAutoRead, _autoReadResponses);
  }

  Future<File?> _cacheAttachmentFromUrl(String url, String? basename) async {
    try {
      final uri = Uri.parse(url);
      final tail =
          (basename != null && basename.isNotEmpty) ? basename : uri.pathSegments.last;
      final safe = tail.replaceAll(RegExp(r'[^\w\-.]+'), '_');
      final dir = await getTemporaryDirectory();
      final path = '${dir.path}/chat_attach_${url.hashCode}_$safe';
      final file = File(path);
      if (await file.exists()) {
        final len = await file.length();
        if (len > 0) {
          return file;
        }
      }
      final response = await http.get(uri);
      if (response.statusCode != 200) {
        return null;
      }
      await file.writeAsBytes(response.bodyBytes);
      return file;
    } catch (_) {
      return null;
    }
  }

  Future<void> _hydrateMessageLocalImage(int index, ChatMessage msg) async {
    if (!msg.isUser ||
        !msg.hasAttachment ||
        !_filenameLooksLikeImage(msg.attachmentName ?? '')) {
      return;
    }
    final url = msg.attachmentUrl;
    if (url == null || url.isEmpty) {
      return;
    }
    final file = await _cacheAttachmentFromUrl(url, msg.attachmentName);
    if (!mounted || file == null) {
      return;
    }
    if (index < 0 || index >= _messages.length) {
      return;
    }
    final current = _messages[index];
    if (current.attachmentUrl != url || !current.isUser) {
      return;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _messages[index] = ChatMessage(
        text: current.text,
        isUser: current.isUser,
        isError: current.isError,
        messageType: current.messageType,
        imageUrl: current.imageUrl,
        attachmentUrl: current.attachmentUrl,
        attachmentName: current.attachmentName,
        attachmentLocalFile: file,
        usedMode: current.usedMode,
        generationSeconds: current.generationSeconds,
      );
    });
  }

  Future<void> _initVoiceServices() async {
    try {
      await _tts.setLanguage('en-US');
      await _tts.setSpeechRate(0.48);
    } catch (_) {}
    // Windows/SAPI + speech_to_text can emit empty JSON callbacks during init; a short delay
    // reduces "Unable to parse JSON — document is empty" log spam and stuck-key races.
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
      await Future<void>.delayed(const Duration(milliseconds: 450));
      if (!mounted) {
        return;
      }
    }
    final ok = await _speech.initialize(
      onStatus: (status) {
        if (!mounted) return;
        if (status == SpeechToText.notListeningStatus ||
            status == SpeechToText.doneStatus) {
          _micPulseController.stop();
          _micPulseController.reset();
          setState(() => _speechListening = false);
        }
      },
      onError: (_) {
        _micPulseController.stop();
        _micPulseController.reset();
        if (mounted) setState(() => _speechListening = false);
      },
    );
    if (mounted) setState(() => _speechAvailable = ok);
  }

  void _onTtsMutedChanged(bool muted) {
    setState(() => _ttsMuted = muted);
    if (muted) {
      unawaited(_tts.stop());
    }
    unawaited(_persistTtsMuted());
  }

  void _onAutoReadChanged(bool enabled) {
    setState(() => _autoReadResponses = enabled);
    unawaited(_persistAutoRead());
  }

  Future<void> _speakAssistantReply(String markdownish) async {
    if (_ttsMuted || !_autoReadResponses) {
      return;
    }
    await _speakMarkdownAloud(markdownish);
  }

  Future<void> _speakMarkdownAloud(String markdownish) async {
    if (_ttsMuted) {
      return;
    }
    final plain = _plainTextForAssistantSpeech(markdownish);
    if (plain.isEmpty) {
      return;
    }
    try {
      await _tts.stop();
      await _tts.speak(plain);
    } catch (_) {}
  }

  /// Windows (and some engines) can omit or break [SpeechRecognitionResult.alternates]; avoid crashing.
  String _safeRecognizedText(SpeechRecognitionResult result) {
    try {
      final alts = result.alternates;
      if (alts.isEmpty) {
        return '';
      }
      final w = alts.first.recognizedWords.trim();
      if (w.isNotEmpty) {
        return w;
      }
    } catch (_) {}
    try {
      return result.recognizedWords.trim();
    } catch (_) {
      return '';
    }
  }

  void _onSpeechResult(SpeechRecognitionResult result) {
    if (!mounted) {
      return;
    }

    var words = _safeRecognizedText(result);
    if (words.isEmpty) {
      try {
        words = result.recognizedWords.trim();
      } catch (_) {}
    }
    if (words.isNotEmpty) {
      _lastRecognizedWords = words;
    }

    if (!result.finalResult) {
      return;
    }

    final effective = words.isNotEmpty ? words : _lastRecognizedWords.trim();
    if (effective.isEmpty) {
      return;
    }

    _speechHandledFinalSend = true;
    final cur = _textController.text.trim();
    _textController.text = cur.isEmpty ? effective : '$cur $effective';
    _textController.selection =
        TextSelection.collapsed(offset: _textController.text.length);

    unawaited(_stopSpeechAndSendAfterFinal());
  }

  Future<void> _stopSpeechAndSendAfterFinal() async {
    try {
      await _speech.stop();
    } catch (_) {}
    if (!mounted) {
      return;
    }
    _micPulseController.stop();
    _micPulseController.reset();
    setState(() => _speechListening = false);
    await _send();
  }

  Future<void> _micPressStart() async {
    if (!_speechAvailable ||
        _sending ||
        !mounted ||
        context.read<ChatState>().preparingMode) {
      return;
    }
    _lastRecognizedWords = '';
    _speechHandledFinalSend = false;
    try {
      if (_speech.isListening) {
        await _speech.stop();
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() => _speechListening = true);
    unawaited(_micPulseController.repeat(reverse: true));
    try {
      await _speech.listen(
        onResult: _onSpeechResult,
        listenFor: const Duration(seconds: 120),
        pauseFor: const Duration(seconds: 12),
        listenOptions: SpeechListenOptions(
          listenMode: ListenMode.dictation,
          partialResults: true,
        ),
      );
    } catch (_) {
      if (mounted) setState(() => _speechListening = false);
      _micPulseController.stop();
      _micPulseController.reset();
    }
  }

  Future<void> _micPressEnd() async {
    _micPulseController.stop();
    _micPulseController.reset();
    try {
      await _speech.stop();
    } catch (_) {}
    if (!mounted) return;

    final skipAppend = _speechHandledFinalSend;
    if (skipAppend) {
      _speechHandledFinalSend = false;
      setState(() => _speechListening = false);
      return;
    }

    setState(() => _speechListening = false);
    final text = _lastRecognizedWords.trim();
    if (text.isEmpty) return;
    final cur = _textController.text.trim();
    _textController.text = cur.isEmpty ? text : '$cur $text';
    _textController.selection =
        TextSelection.collapsed(offset: _textController.text.length);
  }

  int? _parseSessionIdFromJson(Map<String, dynamic> map) {
    final raw = map['session_id'];
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return null;
  }

  /// Reloads folder tree from `GET /folders` (sidebar).
  Future<void> fetchFolders({bool showLoading = true}) async {
    await _fetchFolderTree(showLoading: showLoading);
  }

  Future<void> _fetchFolderTree({bool showLoading = true}) async {
    final url = _foldersUrl;
    if (showLoading) {
      setState(() => _sessionsLoading = true);
    }
    try {
      // ignore: avoid_print
      print('[GET /folders] URL: $url');
      final response = await http.get(Uri.parse(url));
      // ignore: avoid_print
      print('[GET /folders] statusCode=${response.statusCode}');
      // ignore: avoid_print
      print('[GET /folders] body=${response.body}');
      if (!mounted) return;
      if (response.statusCode != 200) {
        return;
      }
      try {
        final decoded = tryDecodeJsonObject(response.body);
        if (decoded == null) {
          // ignore: avoid_print
          print('[GET /folders] empty or non-object JSON body');
          return;
        }
        final tree = FoldersTree.fromJson(decoded);
        if (!mounted) return;
        setState(() {
          _folders
            ..clear()
            ..addAll(tree.folders);
          _unfiledSessions
            ..clear()
            ..addAll(tree.unfiledSessions);
          if (_selectedFolderId != null &&
              !_folders.any((f) => f.id == _selectedFolderId)) {
            _selectedFolderId = null;
          }
        });
      } catch (e, stackTrace) {
        // ignore: avoid_print
        print('[GET /folders] JSON parse error: $e');
        // ignore: avoid_print
        print(stackTrace);
      }
    } catch (e, stackTrace) {
      // ignore: avoid_print
      print('[GET /folders] request error: $e');
      // ignore: avoid_print
      print(stackTrace);
    } finally {
      if (mounted && showLoading) {
        setState(() => _sessionsLoading = false);
      }
    }
  }

  /// Returns the folder id if the session is in a folder, null if unfiled,
  /// and [found] false if not present in the current tree (still allow move).
  ({int? folderId, bool found}) _locateSessionFolder(int sessionId) {
    for (final f in _folders) {
      if (f.sessions.any((s) => s.id == sessionId)) {
        return (folderId: f.id, found: true);
      }
    }
    if (_unfiledSessions.any((s) => s.id == sessionId)) {
      return (folderId: null, found: true);
    }
    return (folderId: null, found: false);
  }

  Future<void> _moveSessionToFolder(int sessionId, int? targetFolderId) async {
    final loc = _locateSessionFolder(sessionId);
    if (loc.found && loc.folderId == targetFolderId) return;

    try {
      final response = await http.patch(
        Uri.parse(_sessionMoveUrl(sessionId)),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
        body: jsonEncode({'folder_id': targetFolderId}),
      );
      if (!mounted) return;
      if (response.statusCode == 200) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Chat moved'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        await fetchFolders(showLoading: false);
        if (mounted) {
          setState(() {});
        }
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Move failed: ${response.statusCode}'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Move failed: $e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _promptCreateFolder() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('New folder'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Name',
            border: OutlineInputBorder(),
          ),
          textCapitalization: TextCapitalization.sentences,
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    // Dialog route may still be animating; dispose after this frame so TextField
    // is fully unmounted (avoids "used after being disposed").
    WidgetsBinding.instance.addPostFrameCallback((_) {
      controller.dispose();
    });
    if (!mounted || name == null || name.isEmpty) return;

    try {
      final response = await http.post(
        Uri.parse(_foldersUrl),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
        body: jsonEncode({'name': name}),
      );
      if (!mounted) return;
      if (response.statusCode == 200) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Folder "$name" created'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        await fetchFolders();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed: ${response.body}'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed: $e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _promptRenameSession(Session session) async {
    final controller = TextEditingController(text: session.title);
    final title = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Rename chat'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Title',
            border: OutlineInputBorder(),
          ),
          textCapitalization: TextCapitalization.sentences,
          onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      controller.dispose();
    });
    if (!mounted || title == null || title.isEmpty) return;

    try {
      final response = await http.patch(
        Uri.parse(_sessionUrl(session.id)),
        headers: {'Content-Type': 'application/json; charset=utf-8'},
        body: jsonEncode({'title': title}),
      );
      if (!mounted) return;
      if (response.statusCode == 200) {
        await fetchFolders(showLoading: false);
        if (mounted) setState(() {});
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Rename failed: ${response.statusCode}'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Rename failed: $e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _confirmDeleteSession(Session session) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete chat?'),
        content: Text(
          'Permanently delete "${session.title}"? This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (!mounted || ok != true) return;

    try {
      final response = await http.delete(Uri.parse(_sessionUrl(session.id)));
      if (!mounted) return;
      if (response.statusCode == 204) {
        if (_currentSessionId == session.id) {
          _startNewChat();
        }
        await fetchFolders(showLoading: false);
        if (!mounted) return;
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Chat deleted'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Delete failed: ${response.statusCode}'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Delete failed: $e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// Clears [_currentSessionId] so the next `/chat` request omits `session_id`
  /// and the backend creates a new session row.
  void _startNewChat() {
    Navigator.of(context).maybePop();
    setState(() {
      _currentSessionId = null;
      _messages.clear();
      _textController.clear();
      _pendingAttachments.clear();
    });
  }

  void _removePendingSlot(int id) {
    setState(() {
      _pendingAttachments.removeWhere((e) => e.id == id);
    });
  }

  Future<void> _uploadPendingSlot(_PendingAttachmentSlot slot) async {
    try {
      final path = slot.localFile.path;
      final req = http.MultipartRequest('POST', Uri.parse(_uploadUrl));
      req.files.add(
        await http.MultipartFile.fromPath(
          'file',
          path,
          filename: slot.displayName,
        ),
      );
      final streamed = await req.send();
      final response = await http.Response.fromStream(streamed);
      if (!mounted) {
        return;
      }
      if (response.statusCode != 200) {
        setState(() => _pendingAttachments.removeWhere((e) => e.id == slot.id));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Upload failed: ${response.statusCode}'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      final map = tryDecodeJsonObject(response.body);
      if (map == null) {
        setState(() => _pendingAttachments.removeWhere((e) => e.id == slot.id));
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Invalid upload response (empty body)'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      final saved = map['filename'] as String?;
      if (saved == null || saved.isEmpty) {
        setState(() => _pendingAttachments.removeWhere((e) => e.id == slot.id));
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Invalid upload response'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      setState(() {
        slot.serverFilename = saved;
        slot.uploading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _pendingAttachments.removeWhere((x) => x.id == slot.id));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Upload failed: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Future<void> _enqueueLocalPathsForUpload(List<String> paths) async {
    if (_sending) {
      return;
    }
    final seen = <String>{};
    for (final raw in paths) {
      final path = raw.trim();
      if (path.isEmpty || seen.contains(path)) {
        continue;
      }
      seen.add(path);
      final file = File(path);
      if (!await file.exists()) {
        continue;
      }
      final id = _pendingAttachmentNextId++;
      final sepIdx = path.replaceAll('\\', '/').lastIndexOf('/');
      final name = sepIdx >= 0 ? path.substring(sepIdx + 1) : path;
      final slot = _PendingAttachmentSlot(
        id: id,
        localFile: file,
        displayName: name,
      );
      setState(() => _pendingAttachments.add(slot));
      unawaited(_uploadPendingSlot(slot));
    }
  }

  void _handleDesktopDrop(DropDoneDetails detail) {
    final paths = <String>[];
    for (final item in detail.files) {
      paths.addAll(_collectFilePathsFromDrop(item));
    }
    if (paths.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No files found in the drop'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    unawaited(_enqueueLocalPathsForUpload(paths));
  }

  Widget _wrapWithDropTarget(Widget child) {
    if (!_dropTargetEnabled) {
      return child;
    }
    return DropTarget(
      onDragEntered: (_) => setState(() => _fileDragHighlight = true),
      onDragExited: (_) => setState(() => _fileDragHighlight = false),
      onDragDone: (d) {
        setState(() => _fileDragHighlight = false);
        _handleDesktopDrop(d);
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          child,
          if (_fileDragHighlight)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: Colors.blue.withValues(alpha: 0.82),
                      width: 2.5,
                    ),
                    color: Colors.blue.withValues(alpha: 0.07),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _pickAndUploadAttachment() async {
    if (_sending) {
      return;
    }
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: [
          'jpg',
          'jpeg',
          'png',
          'gif',
          'webp',
          'bmp',
          'pdf',
          'txt',
          'py',
          'csv',
        ],
        withData: false,
      );
      if (result == null || result.files.isEmpty) {
        return;
      }
      final f = result.files.single;
      final path = f.path;
      if (path == null || path.isEmpty) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Could not read file path'),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
        return;
      }
      await _enqueueLocalPathsForUpload([path]);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Attachment failed: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  Future<void> _openSession(int id) async {
    // ignore: avoid_print
    print('[Sidebar] chat tapped -> currentSessionId=$id');
    final loc = _locateSessionFolder(id);
    Navigator.of(context).maybePop();
    setState(() {
      _currentSessionId = id;
      _selectedFolderId = loc.found ? loc.folderId : _selectedFolderId;
      _messages.clear();
      _loadingHistory = true;
    });

    try {
      final response = await http.get(Uri.parse(_sessionMessagesUrl(id)));
      if (!mounted) return;
      if (response.statusCode == 200) {
        final list = tryDecodeJsonList(response.body);
        if (list == null) {
          setState(() {
            _loadingHistory = false;
            _messages.add(
              ChatMessage(
                text: 'Could not load history (empty or invalid JSON)',
                isUser: false,
                isError: true,
              ),
            );
          });
          return;
        }
        final loaded = <ChatMessage>[];
        for (final item in list) {
          final m = item as Map<String, dynamic>;
          final role = m['role'] as String? ?? '';
          final content = m['content'] as String? ?? '';
          final att = m['attachment_path'] as String? ??
              m['file_path'] as String?;
          final inferred = _inferAssistantVisualFromHistory(role, content);
          loaded.add(
            ChatMessage(
              text: content,
              isUser: role == 'user',
              messageType: inferred.$1,
              imageUrl: inferred.$2,
              attachmentUrl:
                  att != null && att.isNotEmpty ? _uploadsPublicUrl(att) : null,
              attachmentName: att,
              usedMode: m['used_mode'] as String?,
              generationSeconds:
                  (m['generation_duration'] as num?)?.toDouble(),
            ),
          );
        }
        setState(() {
          _messages.addAll(loaded);
          _loadingHistory = false;
        });
        for (var i = 0; i < loaded.length; i++) {
          final msg = loaded[i];
          if (msg.isUser &&
              msg.hasAttachment &&
              _filenameLooksLikeImage(msg.attachmentName ?? '')) {
            unawaited(_hydrateMessageLocalImage(i, msg));
          }
        }
        _scrollToBottom();
      } else {
        setState(() {
          _loadingHistory = false;
          _messages.add(
            ChatMessage(
              text: 'Could not load history (${response.statusCode})',
              isUser: false,
              isError: true,
            ),
          );
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingHistory = false;
        _messages.add(
          ChatMessage(
            text: 'Could not load history: $e',
            isUser: false,
            isError: true,
          ),
        );
      });
    }
  }

  Widget _appBarHeadingTitle() {
    return Consumer<ChatState>(
      builder: (context, chat, _) {
        final theme = Theme.of(context);
        final showOnline = chat.backendConnected;
        return Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (showOnline) ...[
              Tooltip(
                message: 'Backend connected',
                child: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF22C55E).withValues(alpha: 0.45),
                          blurRadius: 5,
                        ),
                      ],
                    ),
                    child: const Padding(
                      padding: EdgeInsets.all(2),
                      child: SizedBox(
                        width: 6,
                        height: 6,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Color(0xFF4ADE80),
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
            Text(
              chat.displayAiName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleLarge,
            ),
          ],
        );
      },
    );
  }

  Widget _sidebarContent({
    required bool compact,
    required bool showCollapseToggle,
  }) {
    return AppSidebar(
      compact: compact,
      folders: _folders,
      unfiledSessions: _unfiledSessions,
      sessionsLoading: _sessionsLoading,
      currentSessionId: _currentSessionId,
      activeFolderId: _selectedFolderId,
      onActiveFolderChanged: (id) => setState(() => _selectedFolderId = id),
      onNewChat: _startNewChat,
      onRefreshTree: () => fetchFolders(),
      onCreateFolder: _promptCreateFolder,
      onOpenSession: _openSession,
      onRenameSession: _promptRenameSession,
      onDeleteSession: _confirmDeleteSession,
      onMoveSession: _moveSessionToFolder,
      locateSessionFolder: _locateSessionFolder,
      showCollapseToggle: showCollapseToggle,
      onToggleCollapse: showCollapseToggle
          ? () => setState(
                () => _desktopSidebarExpanded = !_desktopSidebarExpanded,
              )
          : null,
      ttsMuted: _ttsMuted,
      onTtsMutedChanged: _onTtsMutedChanged,
      autoReadResponses: _autoReadResponses,
      onAutoReadChanged: _onAutoReadChanged,
      onOpenSettings: () {
        Navigator.of(context).push<void>(
          MaterialPageRoute<void>(
            builder: (ctx) => ChangeNotifierProvider(
              create: (_) => SettingsDropdownsNotifier(),
              child: const SettingsScreen(),
            ),
          ),
        );
      },
    );
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      final maxExtent = _scrollController.position.maxScrollExtent;
      _scrollController.animateTo(
        maxExtent,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
    });
  }

  void _focusInputAfterBuild() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _inputFocus.requestFocus();
      }
    });
  }

  Future<void> _copyAiText(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Copied to clipboard'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Widget _buildPooledAttachmentImage({
    required ChatMessage m,
    required double height,
    required BoxFit fit,
    required Color bubbleFg,
    required ThemeData theme,
  }) {
    Widget broken() => Container(
          height: height.clamp(48, 160),
          color: theme.colorScheme.surfaceContainerHighest,
          alignment: Alignment.center,
          child: Icon(
            Icons.broken_image_outlined,
            color: bubbleFg,
          ),
        );

    final local = m.attachmentLocalFile;
    if (local != null && local.existsSync()) {
      return Image.file(
        local,
        height: height,
        fit: fit,
        errorBuilder: (_, __, ___) => broken(),
      );
    }
    final url = m.attachmentUrl;
    if (url != null && url.isNotEmpty) {
      return Image.network(
        url,
        height: height,
        fit: fit,
        errorBuilder: (_, __, ___) => broken(),
      );
    }
    return broken();
  }

  void _onAssistantSpeakPressed(String markdownish) {
    if (_ttsMuted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Turn on "AI voice" in the sidebar to listen'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    unawaited(_speakMarkdownAloud(markdownish));
  }

  void _editUserMessage(int index) {
    final msg = _messages[index];
    if (!msg.isUser || msg.hasAttachment) return;
    final text = msg.text;
    setState(() {
      _messages.removeRange(index, _messages.length);
      _textController.text = text;
      _textController.selection =
          TextSelection.collapsed(offset: text.characters.length);
    });
    _focusInputAfterBuild();
    _resetScrollFollowThenJumpBottom();
  }

  MarkdownStyleSheet _markdownStyle(
    BuildContext context,
    Color foreground,
  ) {
    final theme = Theme.of(context);
    final base = MarkdownStyleSheet.fromTheme(theme);
    final codeBg = theme.colorScheme.surfaceContainerHighest;
    return base.copyWith(
      p: theme.textTheme.bodyLarge?.copyWith(
        color: foreground,
        height: 1.5,
      ),
      h1: base.h1?.copyWith(color: foreground),
      h2: base.h2?.copyWith(color: foreground),
      h3: base.h3?.copyWith(color: foreground),
      h4: base.h4?.copyWith(color: foreground),
      listBullet: base.listBullet?.copyWith(color: foreground),
      tableHead: base.tableHead?.copyWith(color: foreground),
      tableBody: base.tableBody?.copyWith(color: foreground),
      a: base.a?.copyWith(color: theme.colorScheme.primary),
      code: TextStyle(
        fontFamily: 'monospace',
        fontSize: 13,
        height: 1.35,
        color: theme.colorScheme.onSurface,
        backgroundColor: codeBg,
      ),
      blockquote: theme.textTheme.bodyMedium?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
        fontStyle: FontStyle.italic,
      ),
      blockquoteDecoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(
          left: BorderSide(
            color: theme.colorScheme.primary,
            width: 4,
          ),
        ),
      ),
      codeblockDecoration: BoxDecoration(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      codeblockPadding: const EdgeInsets.all(14),
      horizontalRuleDecoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: theme.colorScheme.outlineVariant),
        ),
      ),
    );
  }

  Widget _reasoningCollapsible(
    BuildContext context,
    String reasoning,
    Color foreground,
  ) {
    final subtle = foreground.withValues(alpha: 0.88);
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: EdgeInsets.zero,
          childrenPadding: const EdgeInsets.only(bottom: 6, right: 4),
          collapsedIconColor: subtle,
          iconColor: subtle,
          title: Row(
            children: [
              const Text('💡', style: TextStyle(fontSize: 17)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Show Reasoning',
                  style: TextStyle(
                    color: subtle,
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                  ),
                ),
              ),
            ],
          ),
          children: [
            SelectableText(
              reasoning,
              style: TextStyle(
                color: foreground.withValues(alpha: 0.78),
                fontSize: 13,
                height: 1.45,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAiMessageBody(
    BuildContext context,
    ChatMessage m,
    Color foreground,
  ) {
    if (m.isError) {
      return SelectableText(
        m.text,
        style: Theme.of(context).textTheme.bodyLarge?.copyWith(
              color: foreground,
              height: 1.45,
            ),
      );
    }
    final split = splitAssistantReasoning(m.text);
    final mdData = split.body.trim().isEmpty ? '\u200b' : split.body;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (split.reasoning != null && split.reasoning!.trim().isNotEmpty)
          _reasoningCollapsible(context, split.reasoning!.trim(), foreground),
        MarkdownBody(
          data: mdData,
          selectable: true,
          styleSheet: _markdownStyle(context, foreground),
          builders: <String, MarkdownElementBuilder>{
            'pre': _kCopyablePreBuilder,
          },
        ),
      ],
    );
  }

  static const Color _kModeFlash = Color(0xFF22C55E);
  static const Color _kModeBrain = Color(0xFF3B82F6);
  static const Color _kModeUltimate = Color(0xFFA855F7);
  static const Color _kModeArtist = Color(0xFFF59E0B);

  void _onComposerAttachMenuSelected(String value, ChatState chatState) {
    switch (value) {
      case 'attach':
        unawaited(_pickAndUploadAttachment());
        return;
      case 'flash':
        unawaited(chatState.selectModeForUser(ChatMode.flash));
        return;
      case 'brain':
        unawaited(chatState.selectModeForUser(ChatMode.brain));
        return;
      case 'ultimate':
        unawaited(chatState.selectModeForUser(ChatMode.ultimate));
        return;
      case 'artist':
        unawaited(chatState.selectModeForUser(ChatMode.artist));
        return;
      default:
        return;
    }
  }

  PopupMenuItem<String> _composerModeMenuItem({
    required ThemeData theme,
    required ChatState chatState,
    required bool modeSwitchDisabled,
    required String value,
    required ChatMode mode,
    required String emoji,
    required String title,
    required String subtitle,
  }) {
    final selected = chatState.chatMode == mode;
    return PopupMenuItem<String>(
      value: value,
      enabled: !modeSwitchDisabled,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 28,
            child: Text(emoji, style: const TextStyle(fontSize: 18)),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    height: 1.2,
                  ),
                ),
              ],
            ),
          ),
          if (selected)
            Icon(
              Icons.check_rounded,
              size: 22,
              color: theme.colorScheme.primary,
            ),
        ],
      ),
    );
  }

  Widget _buildComposerAttachMenuButton({
    required ThemeData theme,
    required ChatState chatState,
    required bool inputLocked,
  }) {
    final uploading = _pendingSlotsUploading;
    final modeSwitchDisabled = _sending || chatState.preparingMode;

    return PopupMenuButton<String>(
      tooltip: uploading
          ? 'Uploading…'
          : 'Attach file or choose thinking mode',
      enabled: !inputLocked && !uploading,
      position: PopupMenuPosition.under,
      offset: const Offset(0, 4),
      onSelected: (v) => _onComposerAttachMenuSelected(v, chatState),
      itemBuilder: (context) => <PopupMenuEntry<String>>[
        PopupMenuItem<String>(
          value: 'attach',
          enabled: !inputLocked,
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(
              Icons.attach_file_outlined,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            title: const Text('Attach image or PDF'),
            subtitle: Text(
              'Send a file with your next message',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
        const PopupMenuDivider(height: 1),
        PopupMenuItem<String>(
          enabled: false,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Text(
            'Thinking mode',
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
        ),
        _composerModeMenuItem(
          theme: theme,
          chatState: chatState,
          modeSwitchDisabled: modeSwitchDisabled,
          value: 'flash',
          mode: ChatMode.flash,
          emoji: '⚡',
          title: 'Flash',
          subtitle: 'Brief answers',
        ),
        _composerModeMenuItem(
          theme: theme,
          chatState: chatState,
          modeSwitchDisabled: modeSwitchDisabled,
          value: 'brain',
          mode: ChatMode.brain,
          emoji: '🧠',
          title: 'Brain',
          subtitle: 'Balanced replies',
        ),
        _composerModeMenuItem(
          theme: theme,
          chatState: chatState,
          modeSwitchDisabled: modeSwitchDisabled,
          value: 'ultimate',
          mode: ChatMode.ultimate,
          emoji: '💎',
          title: 'Ultimate',
          subtitle: 'Deep reasoning',
        ),
        _composerModeMenuItem(
          theme: theme,
          chatState: chatState,
          modeSwitchDisabled: modeSwitchDisabled,
          value: 'artist',
          mode: ChatMode.artist,
          emoji: '🎨',
          title: 'Artist',
          subtitle: 'Generate images (SDXL)',
        ),
      ],
      child: SizedBox(
        width: 48,
        height: 48,
        child: Center(
          child: uploading
              ? SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: theme.colorScheme.primary,
                  ),
                )
              : Icon(
                  Icons.attach_file,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
        ),
      ),
    );
  }

  Widget _buildThinkingModeSelector(ThemeData theme) {
    final chatState = context.watch<ChatState>();
    final disabled = _sending;
    final prep = chatState.preparingMode;

    Widget modeButton({
      required ChatMode mode,
      required String tooltip,
      required Color accent,
      String? emoji,
      String? textLabel,
    }) {
      assert(emoji != null || textLabel != null);
      final selected = chatState.chatMode == mode;
      final fg = selected ? accent : theme.colorScheme.onSurfaceVariant;
      final Widget iconChild = textLabel != null
          ? FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                textLabel,
                textAlign: TextAlign.center,
                maxLines: 2,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: fg,
                  fontWeight: FontWeight.w600,
                  height: 1.1,
                ),
              ),
            )
          : Text(
              emoji!,
              style: TextStyle(fontSize: 22, color: fg),
            );
      return Expanded(
        child: IconButton(
          tooltip: tooltip,
          onPressed: disabled
              ? null
              : () => unawaited(chatState.selectModeForUser(mode)),
          style: IconButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 14),
            backgroundColor: selected
                ? accent.withValues(alpha: 0.22)
                : theme.colorScheme.surfaceContainerHighest
                    .withValues(alpha: 0.4),
            foregroundColor: fg,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(
                color: selected
                    ? accent
                    : theme.colorScheme.outlineVariant
                        .withValues(alpha: 0.5),
                width: selected ? 2 : 1,
              ),
            ),
          ),
          icon: iconChild,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Thinking Mode',
          style: theme.textTheme.labelLarge?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            modeButton(
              mode: ChatMode.flash,
              emoji: '⚡',
              tooltip: 'Flash — brief answers',
              accent: _kModeFlash,
            ),
            const SizedBox(width: 8),
            modeButton(
              mode: ChatMode.brain,
              emoji: '🧠',
              tooltip: 'Brain — balanced',
              accent: _kModeBrain,
            ),
            const SizedBox(width: 8),
            modeButton(
              mode: ChatMode.ultimate,
              emoji: '💎',
              tooltip: 'Ultimate — DeepSeek reasoning',
              accent: _kModeUltimate,
            ),
            const SizedBox(width: 8),
            modeButton(
              mode: ChatMode.artist,
              textLabel: '🎨 Artist',
              tooltip: 'Artist — vivid, visual answers',
              accent: _kModeArtist,
            ),
          ],
        ),
        if (prep) ...[
          const SizedBox(height: 10),
          Material(
            borderRadius: BorderRadius.circular(10),
            color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Preparing AI…',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Loading the selected model into memory. Send is paused briefly.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      minHeight: 4,
                      backgroundColor: theme.colorScheme.outlineVariant
                          .withValues(alpha: 0.35),
                      color: theme.colorScheme.tertiary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _send() async {
    final prompt = _textController.text.trim();
    if (_sending) {
      return;
    }

    if (context.read<ChatState>().preparingMode) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Preparing AI — try again in a moment'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    if (_pendingAttachments.any((e) => e.uploading)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Wait for file uploads to finish'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    final readySlots =
        _pendingAttachments.where((e) => e.isReady).toList(growable: false);
    if (prompt.isEmpty && readySlots.isEmpty) {
      return;
    }

    await _tts.stop();

    if (readySlots.isEmpty) {
      await _postChatRound(
        userBubbleText: prompt,
        prompt: prompt,
        attachmentFilename: null,
        attachmentLocal: null,
      );
      return;
    }

    setState(() {
      for (final s in readySlots) {
        _pendingAttachments.remove(s);
      }
      _textController.clear();
      _sending = true;
    });
    _startGenerationScrollTicker();
    _resetScrollFollowThenJumpBottom();

    String? lastReply;
    try {
      for (var i = 0; i < readySlots.length; i++) {
        if (!mounted) {
          return;
        }
        final slot = readySlots[i];
        final fn = slot.serverFilename!;
        final payloadPrompt = i == 0 ? prompt : '';
        final fallback = _defaultAttachmentBubbleText(slot.displayName);
        final bubbleText = payloadPrompt.isNotEmpty ? payloadPrompt : fallback;

        setState(() {
          _messages.add(
            ChatMessage(
              text: bubbleText,
              isUser: true,
              attachmentUrl: _uploadsPublicUrl(fn),
              attachmentName: fn,
              attachmentLocalFile: slot.localFile,
            ),
          );
        });
        _maybeScrollToBottom();

        final reply = await _postChatRound(
          userBubbleText: bubbleText,
          prompt: payloadPrompt,
          attachmentFilename: fn,
          attachmentLocal: slot.localFile,
          appendUserBubble: false,
          setSendingFlag: false,
        );
        if (reply == null) {
          break;
        }
        lastReply = reply;
      }

      if (lastReply != null) {
        unawaited(_speakAssistantReply(lastReply));
      }
      await fetchFolders(showLoading: false);
      if (mounted) {
        setState(() {});
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
        _generationScrollTicker?.cancel();
        _generationScrollTicker = null;
        _maybeScrollToBottom();
      }
    }
  }

  /// One user + assistant exchange. When [appendUserBubble] is true, adds the user
  /// bubble and clears the input (text-only or single-attachment sends).
  Future<String?> _postChatRound({
    required String userBubbleText,
    required String prompt,
    String? attachmentFilename,
    File? attachmentLocal,
    bool appendUserBubble = true,
    bool setSendingFlag = true,
  }) async {
    if (setSendingFlag) {
      setState(() => _sending = true);
      _startGenerationScrollTicker();
    }

    if (appendUserBubble) {
      setState(() {
        _messages.add(
          ChatMessage(
            text: userBubbleText,
            isUser: true,
            attachmentUrl: attachmentFilename != null
                ? _uploadsPublicUrl(attachmentFilename)
                : null,
            attachmentName: attachmentFilename,
            attachmentLocalFile: attachmentLocal,
          ),
        );
        _textController.clear();
      });
      _resetScrollFollowThenJumpBottom();
    }

    try {
      final mode = context.read<ChatState>().chatMode;
      final payload = <String, dynamic>{
        'prompt': prompt,
        'mode': mode.apiLabel,
      };
      if (attachmentFilename != null) {
        payload['attachment_filename'] = attachmentFilename;
      }
      if (_currentSessionId != null) {
        payload['session_id'] = _currentSessionId;
      } else {
        payload['folder_id'] = _selectedFolderId;
      }

      // Artist mode (text-only): SDXL placeholder with timer (see [pendingArtistMode]).
      if (mode == ChatMode.artist &&
          attachmentFilename == null &&
          _messages.isNotEmpty &&
          _messages.last.isUser) {
        final hasArtistPlaceholder = _messages.length >= 2 &&
            !_messages.last.isUser &&
            _messages.last.isGenerating &&
            _messages.last.pendingArtistMode;
        if (!hasArtistPlaceholder) {
          setState(() {
            _messages.add(
              ChatMessage(
                text:
                    '🎨 Artist Specialist is painting your request... please wait.',
                isUser: false,
                isGenerating: true,
                pendingArtistMode: true,
              ),
            );
          });
          _maybeScrollToBottom();
        }
      } else if (_promptContainsDrawForImageWorker(prompt) &&
          _messages.isNotEmpty &&
          _messages.last.isUser) {
        final hasPlaceholder = _messages.length >= 2 &&
            !_messages.last.isUser &&
            _messages.last.isGenerating &&
            _messages.last.pendingImageWorker;
        if (!hasPlaceholder) {
          setState(() {
            _messages.add(
              ChatMessage(
                text:
                    '🎨 Specialist Worker: Image Generation in progress...',
                isUser: false,
                isGenerating: true,
                pendingImageWorker: true,
              ),
            );
          });
          _maybeScrollToBottom();
        }
      }

      final res = await kApiDio.post<Map<String, dynamic>>(
        '/chat',
        data: payload,
      );

      if (!mounted) {
        return null;
      }

      if (res.statusCode == 200 && res.data != null) {
        final map = Map<String, dynamic>.from(res.data!);
        final reply = map['response'] as String? ?? '';
        final sid = _parseSessionIdFromJson(map);
        final usedMode = map['used_mode'] as String?;
        final genSec = (map['generation_duration'] as num?)?.toDouble();
        final visual = _parseChatResponseVisual(map);
        setState(() {
          if (sid != null) {
            _currentSessionId = sid;
          }
          if (_messages.isNotEmpty &&
              !_messages.last.isUser &&
              _messages.last.isGenerating &&
              (_messages.last.pendingImageWorker ||
                  _messages.last.pendingArtistMode)) {
            _messages.removeLast();
          }
          _messages.add(
            ChatMessage(
              text: reply,
              isUser: false,
              messageType: visual.$1,
              imageUrl: visual.$2,
              usedMode: usedMode,
              generationSeconds: genSec,
            ),
          );
        });
        _maybeScrollToBottom();
        if (appendUserBubble) {
          unawaited(_speakAssistantReply(reply));
          await fetchFolders(showLoading: false);
          if (mounted) {
            setState(() {});
          }
        }
        return reply;
      }
      final errBody = res.data == null
          ? ''
          : res.data is String
              ? res.data as String
              : jsonEncode(res.data);
      setState(() {
        if (_messages.isNotEmpty &&
            _messages.last.isGenerating &&
            (_messages.last.pendingImageWorker ||
                _messages.last.pendingArtistMode)) {
          _messages.removeLast();
        }
        _messages.add(
          ChatMessage(
            text: 'Error ${res.statusCode}: $errBody',
            isUser: false,
            isError: true,
          ),
        );
      });
      _maybeScrollToBottom();
      return null;
    } catch (e) {
      if (!mounted) {
        return null;
      }
      setState(() {
        if (_messages.isNotEmpty &&
            _messages.last.isGenerating &&
            (_messages.last.pendingImageWorker ||
                _messages.last.pendingArtistMode)) {
          _messages.removeLast();
        }
        _messages.add(
          ChatMessage(text: 'Request failed: $e', isUser: false, isError: true),
        );
      });
      _maybeScrollToBottom();
      return null;
    } finally {
      if (setSendingFlag && mounted) {
        setState(() => _sending = false);
        _generationScrollTicker?.cancel();
        _generationScrollTicker = null;
        _maybeScrollToBottom();
      }
    }
  }

  Widget _buildPendingAttachmentStrip(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 102,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: _pendingAttachments.length,
            separatorBuilder: (_, __) => const SizedBox(width: 10),
            itemBuilder: (context, i) {
              return _buildPendingSlotTile(theme, _pendingAttachments[i]);
            },
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _buildPendingSlotTile(ThemeData theme, _PendingAttachmentSlot s) {
    final isImg = _filenameLooksLikeImage(s.displayName);
    return SizedBox(
      width: isImg ? 92 : 160,
      child: Material(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 28, 8, 8),
              child: Center(
                child: isImg
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            Image.file(
                              s.localFile,
                              width: 68,
                              height: 68,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) {
                                final fn = s.serverFilename;
                                if (fn != null) {
                                  return Image.network(
                                    _uploadsPublicUrl(fn),
                                    width: 68,
                                    height: 68,
                                    fit: BoxFit.cover,
                                  );
                                }
                                return Icon(
                                  Icons.broken_image_outlined,
                                  color: theme.colorScheme.onSurfaceVariant,
                                );
                              },
                            ),
                            if (s.uploading)
                              Container(
                                width: 68,
                                height: 68,
                                color: Colors.black26,
                                child: const Center(
                                  child: SizedBox(
                                    width: 28,
                                    height: 28,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      )
                    : Row(
                        children: [
                          Icon(
                            Icons.insert_drive_file_outlined,
                            size: 32,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              s.displayName,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                          if (s.uploading)
                            const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                              ),
                            ),
                        ],
                      ),
              ),
            ),
            Positioned(
              top: 2,
              right: 2,
              child: IconButton(
                icon: const Icon(Icons.close, size: 18),
                tooltip: 'Remove',
                onPressed: () => _removePendingSlot(s.id),
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints:
                    const BoxConstraints(minWidth: 30, minHeight: 30),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Bottom-right performance line for assistant bubbles (emoji + mode • duration).
  Widget _buildAiMessagePerfFooter(ThemeData theme, ChatMessage m) {
    final line = _aiBubblePerfLine(m);
    if (line.isEmpty) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Align(
        alignment: Alignment.centerRight,
        child: Text(
          line,
          textAlign: TextAlign.right,
          style: TextStyle(
            fontSize: 10,
            height: 1.25,
            letterSpacing: 0.15,
            color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.42),
          ),
        ),
      ),
    );
  }

  Widget _buildMessageBubble(BuildContext context, ChatMessage m, int index) {
    final theme = Theme.of(context);
    final isUser = m.isUser;

    Color bubbleBg;
    Color bubbleFg;
    if (m.isError) {
      bubbleBg = theme.colorScheme.errorContainer;
      bubbleFg = theme.colorScheme.onErrorContainer;
    } else if (isUser) {
      bubbleBg = theme.colorScheme.primary;
      bubbleFg = theme.colorScheme.onPrimary;
    } else {
      bubbleBg = theme.colorScheme.surfaceContainerHigh;
      bubbleFg = theme.colorScheme.onSurface;
    }

    final borderRadius = BorderRadius.only(
      topLeft: const Radius.circular(22),
      topRight: const Radius.circular(22),
      bottomLeft: Radius.circular(isUser ? 22 : 8),
      bottomRight: Radius.circular(isUser ? 8 : 22),
    );

    Widget? attachmentStrip;
    if (m.hasAttachment) {
      attachmentStrip = ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: _filenameLooksLikeImage(m.attachmentName ?? '')
            ? _buildPooledAttachmentImage(
                m: m,
                height: 120,
                fit: BoxFit.cover,
                bubbleFg: bubbleFg,
                theme: theme,
              )
            : Container(
                height: 72,
                padding: const EdgeInsets.all(12),
                color: theme.colorScheme.surfaceContainerHighest,
                child: Row(
                  children: [
                    Icon(
                      _attachmentIconForFilename(
                        m.attachmentName ?? '',
                      ),
                      color: bubbleFg,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        m.attachmentName ?? 'Attachment',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: bubbleFg,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
      );
    }

    final bubble = MessageBubble(
      message: m,
      index: index,
      theme: theme,
      bubbleBg: bubbleBg,
      bubbleFg: bubbleFg,
      borderRadius: borderRadius,
      ttsMuted: _ttsMuted,
      attachmentStrip: attachmentStrip,
      buildAssistantMarkdown: _buildAiMessageBody,
      buildPerfFooter: _buildAiMessagePerfFooter,
      onEditUserMessage: _editUserMessage,
      onCopyEntireMessage: _copyAiText,
      onSpeakAssistant: _onAssistantSpeakPressed,
    );

    final maxBubbleWidth = MediaQuery.sizeOf(context).width * 0.88;

    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Row(
        mainAxisAlignment:
            isUser ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (!isUser) ...[
            CircleAvatar(
              radius: 18,
              backgroundColor: theme.colorScheme.secondaryContainer,
              child: Icon(
                m.isError
                    ? Icons.error_outline_rounded
                    : Icons.smart_toy_rounded,
                size: 22,
                color: theme.colorScheme.onSecondaryContainer,
              ),
            ),
            const SizedBox(width: 10),
          ],
          Flexible(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxBubbleWidth),
              child: bubble,
            ),
          ),
          if (isUser) ...[
            const SizedBox(width: 10),
            CircleAvatar(
              radius: 18,
              backgroundColor: theme.colorScheme.tertiaryContainer,
              child: Icon(
                Icons.person_rounded,
                size: 22,
                color: theme.colorScheme.onTertiaryContainer,
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final chatState = context.watch<ChatState>();
    final inputLocked = _sending || chatState.preparingMode;
    final useRail =
        MediaQuery.sizeOf(context).width > kSidebarBreakpointWidth;

    final chatBody = Column(
      children: [
        if (_sending)
          LinearProgressIndicator(
            minHeight: 3,
            backgroundColor: theme.colorScheme.surfaceContainerHighest
                .withValues(alpha: 0.5),
            color: theme.colorScheme.primary,
          ),
        if (chatState.preparingMode)
          LinearProgressIndicator(
            minHeight: 2,
            backgroundColor: theme.colorScheme.surfaceContainerHighest
                .withValues(alpha: 0.5),
            color: theme.colorScheme.tertiary,
          ),
        Expanded(
          child: _loadingHistory
              ? const Center(child: CircularProgressIndicator())
              : _messages.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(32),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.chat_bubble_outline_rounded,
                              size: 56,
                              color: theme.colorScheme.outline,
                            ),
                            const SizedBox(height: 20),
                            Text(
                              'Start a conversation',
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              'Replies support Markdown. Use Edit on your messages '
                              'to revise and resend. Copy appears on assistant messages.',
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                                height: 1.4,
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      padding: const EdgeInsets.fromLTRB(12, 16, 12, 16),
                      itemCount: _messages.length +
                          (_sending && !_suppressTypingForImagePlaceholder
                              ? 1
                              : 0),
                      itemBuilder: (context, index) {
                        if (_sending &&
                            !_suppressTypingForImagePlaceholder &&
                            index == _messages.length) {
                          final ultimate =
                              chatState.chatMode == ChatMode.ultimate;
                          return _TypingIndicator(
                            colorScheme: theme.colorScheme,
                            deepThinking: ultimate,
                            statusText: ultimate
                                ? 'DeepSeek is reasoning... this may take 30-60 seconds.'
                                : 'Typing…',
                          );
                        }
                        return _buildMessageBubble(
                          context,
                          _messages[index],
                          index,
                        );
                      },
                    ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            boxShadow: [
              BoxShadow(
                color: theme.shadowColor.withValues(alpha: 0.08),
                blurRadius: 12,
                offset: const Offset(0, -4),
              ),
            ],
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_pendingAttachments.isNotEmpty)
                    _buildPendingAttachmentStrip(theme),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: _buildThinkingModeSelector(theme),
                  ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      _buildComposerAttachMenuButton(
                        theme: theme,
                        chatState: chatState,
                        inputLocked: inputLocked,
                      ),
                      Expanded(
                        child: TextField(
                          controller: _textController,
                          focusNode: _inputFocus,
                          decoration: InputDecoration(
                            hintText: 'Ask anything',
                            filled: true,
                            fillColor: theme.colorScheme.surfaceContainerHighest
                                .withValues(alpha: 0.6),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24),
                              borderSide: BorderSide.none,
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24),
                              borderSide: BorderSide(
                                color: theme.colorScheme.outlineVariant
                                    .withValues(alpha: 0.5),
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(24),
                              borderSide: BorderSide(
                                color: theme.colorScheme.primary,
                                width: 2,
                              ),
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 14,
                            ),
                          ),
                          minLines: 1,
                          maxLines: 6,
                          textCapitalization: TextCapitalization.sentences,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) {
                            if (!inputLocked) {
                              _send();
                            }
                          },
                        ),
                      ),
                      const SizedBox(width: 6),
                      Tooltip(
                        message: _speechAvailable
                            ? 'Hold to dictate'
                            : 'Speech input not available',
                        child: ScaleTransition(
                          scale: Tween<double>(begin: 1.0, end: 1.14).animate(
                            CurvedAnimation(
                              parent: _micPulseController,
                              curve: Curves.easeInOut,
                            ),
                          ),
                          child: Material(
                            color: _speechListening
                                ? theme.colorScheme.errorContainer
                                    .withValues(alpha: 0.45)
                                : theme.colorScheme.surfaceContainerHighest
                                    .withValues(alpha: 0.55),
                            shape: const CircleBorder(),
                            elevation: _speechListening ? 3 : 0,
                            shadowColor: _speechListening
                                ? theme.colorScheme.error.withValues(alpha: 0.45)
                                : Colors.transparent,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTapDown: !_speechAvailable || inputLocked
                                  ? null
                                  : (_) => unawaited(_micPressStart()),
                              onTapUp: !_speechAvailable
                                  ? null
                                  : (_) => unawaited(_micPressEnd()),
                              onTapCancel: !_speechAvailable
                                  ? null
                                  : () => unawaited(_micPressEnd()),
                              child: SizedBox(
                                width: 48,
                                height: 48,
                                child: Icon(
                                  Icons.mic_rounded,
                                  color: !_speechAvailable
                                      ? theme.colorScheme.outline
                                      : _speechListening
                                          ? theme.colorScheme.error
                                          : theme.colorScheme.primary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      FilledButton(
                        onPressed: inputLocked ? null : _send,
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.all(18),
                          minimumSize: const Size(52, 52),
                          shape: const CircleBorder(),
                        ),
                        child: _sending
                            ? SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.5,
                                  color: theme.colorScheme.onPrimary,
                                ),
                              )
                            : Icon(
                                Icons.send_rounded,
                                color: theme.colorScheme.onPrimary,
                              ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );

    if (!useRail) {
      return Scaffold(
        appBar: AppBar(
          title: _appBarHeadingTitle(),
          centerTitle: true,
          scrolledUnderElevation: 1,
        ),
        drawer: Drawer(
          width: kSidebarExpandedWidth,
          child: _sidebarContent(
            compact: false,
            showCollapseToggle: false,
          ),
        ),
        body: _wrapWithDropTarget(chatBody),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          width: _desktopSidebarExpanded
              ? kSidebarExpandedWidth
              : kSidebarCollapsedWidth,
          child: _sidebarContent(
            compact: !_desktopSidebarExpanded,
            showCollapseToggle: true,
          ),
        ),
        VerticalDivider(
          width: 1,
          thickness: 1,
          color: theme.dividerColor,
        ),
        Expanded(
          child: Scaffold(
            appBar: AppBar(
              automaticallyImplyLeading: false,
              title: _appBarHeadingTitle(),
              centerTitle: true,
              scrolledUnderElevation: 1,
            ),
            body: _wrapWithDropTarget(chatBody),
          ),
        ),
      ],
    );
  }
}

class _TypingIndicator extends StatefulWidget {
  const _TypingIndicator({
    required this.colorScheme,
    this.statusText = 'Typing…',
    this.deepThinking = false,
  });

  final ColorScheme colorScheme;
  final String statusText;
  /// When true, show only status text (no dot “spinner”) for long R1 turns.
  final bool deepThinking;

  @override
  State<_TypingIndicator> createState() => _TypingIndicatorState();
}

class _TypingIndicatorState extends State<_TypingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  Stopwatch? _ultimateStopwatch;
  Timer? _ultimateTimerTick;

  static String _formatUltimateElapsed(Duration d) {
    final totalSec = d.inMilliseconds / 1000.0;
    if (totalSec < 60) {
      return '${totalSec.toStringAsFixed(1)} s';
    }
    final m = d.inMinutes;
    final s = totalSec - m * 60;
    return '${m}m ${s.toStringAsFixed(0)} s';
  }

  void _startUltimateStopwatch() {
    _ultimateTimerTick?.cancel();
    _ultimateStopwatch?.stop();
    _ultimateStopwatch = Stopwatch()..start();
    _ultimateTimerTick = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (mounted) {
        setState(() {});
      }
    });
  }

  void _stopUltimateStopwatch() {
    _ultimateTimerTick?.cancel();
    _ultimateTimerTick = null;
    _ultimateStopwatch?.stop();
    _ultimateStopwatch = null;
  }

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
    if (!widget.deepThinking) {
      _ctrl.repeat();
    } else {
      _startUltimateStopwatch();
    }
  }

  @override
  void didUpdateWidget(covariant _TypingIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.deepThinking != widget.deepThinking) {
      if (widget.deepThinking) {
        _ctrl.stop();
        _startUltimateStopwatch();
      } else {
        _stopUltimateStopwatch();
        _ctrl.repeat();
      }
    }
  }

  @override
  void dispose() {
    _stopUltimateStopwatch();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CircleAvatar(
            radius: 18,
            backgroundColor: widget.colorScheme.secondaryContainer,
            child: Icon(
              Icons.smart_toy_rounded,
              size: 22,
              color: widget.colorScheme.onSecondaryContainer,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: widget.deepThinking
                ? DecoratedBox(
                    decoration: BoxDecoration(
                      color: widget.colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(22),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 14,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Expanded(
                            child: Text(
                              widget.statusText,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                                height: 1.4,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Text(
                            _formatUltimateElapsed(
                              _ultimateStopwatch?.elapsed ??
                                  Duration.zero,
                            ),
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                              color: widget.colorScheme.tertiary
                                  .withValues(alpha: 0.9),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 14,
                        ),
                        decoration: BoxDecoration(
                          color: widget.colorScheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(22),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: List.generate(3, (i) {
                            return AnimatedBuilder(
                              animation: _ctrl,
                              builder: (context, child) {
                                final t = (_ctrl.value + i * 0.2) % 1.0;
                                final opacity = 0.35 +
                                    0.65 *
                                        (t < 0.5 ? t * 2 : 2 - t * 2);
                                return Padding(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 2),
                                  child: Opacity(
                                    opacity: opacity,
                                    child: Container(
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        color: widget.colorScheme
                                            .onSurfaceVariant,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                  ),
                                );
                              },
                            );
                          }),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          widget.statusText,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
