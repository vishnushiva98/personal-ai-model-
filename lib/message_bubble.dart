import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'assistant_markdown.dart';
import 'chat_models.dart';

/// Fetches an image from [url] and writes it to Downloads (or app documents).
Future<void> downloadChatImage(BuildContext context, String url) async {
  try {
    final uri = Uri.parse(url);
    final res = await http.get(uri);
    if (res.statusCode != 200) {
      throw Exception('HTTP ${res.statusCode}');
    }
    Directory dir;
    try {
      dir = await getDownloadsDirectory() ??
          await getApplicationDocumentsDirectory();
    } catch (_) {
      dir = await getApplicationDocumentsDirectory();
    }
    final seg =
        uri.pathSegments.isNotEmpty ? uri.pathSegments.last : 'ai_image.png';
    var safe = seg.replaceAll(RegExp(r'[^\w\-.]+'), '_');
    if (safe.isEmpty) safe = 'ai_image';
    if (!RegExp(r'\.(png|jpg|jpeg|webp)$', caseSensitive: false)
        .hasMatch(safe)) {
      safe = '$safe.png';
    }
    var path = '${dir.path}${Platform.pathSeparator}$safe';
    if (await File(path).exists()) {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      path =
          '${dir.path}${Platform.pathSeparator}ai_image_$stamp.png';
    }
    await File(path).writeAsBytes(res.bodyBytes);
    if (context.mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Saved to ${path.replaceAll('\\', '/')}'),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
        ),
      );
    }
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Download failed: $e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }
}

/// Chat bubble card: user text, assistant markdown or image, actions.
class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.message,
    required this.index,
    required this.theme,
    required this.bubbleBg,
    required this.bubbleFg,
    required this.borderRadius,
    required this.ttsMuted,
    this.attachmentStrip,
    required this.buildAssistantMarkdown,
    required this.buildImageCaptionMarkdown,
    required this.buildPerfFooter,
    required this.onEditUserMessage,
    required this.onCopyEntireMessage,
    required this.onSpeakAssistant,
  });

  final ChatMessage message;
  final int index;
  final ThemeData theme;
  final Color bubbleBg;
  final Color bubbleFg;
  final BorderRadius borderRadius;
  final bool ttsMuted;
  final Widget? attachmentStrip;
  final Widget Function(BuildContext context, ChatMessage m, Color fg)
      buildAssistantMarkdown;
  /// Markdown above image tiles (fenced blocks get Smart Copy on ```).
  final Widget Function(BuildContext context, String markdownCaption, Color fg)
      buildImageCaptionMarkdown;
  final Widget Function(ThemeData theme, ChatMessage m) buildPerfFooter;
  final void Function(int index) onEditUserMessage;
  final void Function(String text) onCopyEntireMessage;
  final void Function(String text) onSpeakAssistant;

  @override
  Widget build(BuildContext context) {
    final isUser = message.isUser;
    return Material(
      color: bubbleBg,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      borderRadius: borderRadius,
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (attachmentStrip != null) ...[
              attachmentStrip!,
              const SizedBox(height: 8),
            ],
            if (isUser && message.text.trim().isNotEmpty)
              SelectableText(
                message.text,
                style: theme.textTheme.bodyLarge?.copyWith(
                  color: bubbleFg,
                  height: 1.45,
                ),
              )
            else if (!isUser)
              message.isGenerating && message.pendingArtistMode
                  ? _ArtistModeLoadingBubble(foreground: bubbleFg, theme: theme)
                  : message.isGenerating && message.pendingImageWorker
                      ? _ImageWorkerLoadingBubble(
                          foreground: bubbleFg,
                          theme: theme,
                        )
                      : message.messageType == MessageType.image
                          ? _AssistantImageTile(
                              message: message,
                              foreground: bubbleFg,
                              theme: theme,
                              buildCaptionMarkdown: buildImageCaptionMarkdown,
                            )
                          : buildAssistantMarkdown(context, message, bubbleFg),
            if (!isUser && !message.isError && !message.isGenerating) buildPerfFooter(theme, message),
            const SizedBox(height: 4),
            if (isUser)
              Align(
                alignment: Alignment.centerRight,
                child: IconButton(
                  tooltip: 'Edit and resend',
                  onPressed: message.hasAttachment
                      ? null
                      : () => onEditUserMessage(index),
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(
                    foregroundColor: bubbleFg.withValues(alpha: 0.85),
                    minimumSize: const Size(40, 40),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  icon: const Icon(Icons.edit_outlined, size: 20),
                ),
              )
            else if (!message.isGenerating)
              Align(
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Copy entire message',
                      onPressed: () => onCopyEntireMessage(message.text),
                      visualDensity: VisualDensity.compact,
                      style: IconButton.styleFrom(
                        foregroundColor: bubbleFg.withValues(alpha: 0.8),
                        minimumSize: const Size(40, 40),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      icon: const Icon(Icons.copy_rounded, size: 20),
                    ),
                    IconButton(
                      tooltip: 'Read aloud',
                      onPressed: () => onSpeakAssistant(message.text),
                      visualDensity: VisualDensity.compact,
                      style: IconButton.styleFrom(
                        foregroundColor: bubbleFg.withValues(alpha: 0.8),
                        minimumSize: const Size(40, 40),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      icon: Icon(
                        Icons.volume_up_rounded,
                        size: 20,
                        color: ttsMuted
                            ? bubbleFg.withValues(alpha: 0.35)
                            : bubbleFg.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Shown while Artist mode is generating an image on the server (includes live elapsed timer).
class _ArtistModeLoadingBubble extends StatefulWidget {
  const _ArtistModeLoadingBubble({
    required this.foreground,
    required this.theme,
  });

  final Color foreground;
  final ThemeData theme;

  @override
  State<_ArtistModeLoadingBubble> createState() =>
      _ArtistModeLoadingBubbleState();
}

class _ArtistModeLoadingBubbleState extends State<_ArtistModeLoadingBubble> {
  late final DateTime _startedAt;
  Timer? _tick;
  Timer? _phaseTimer;
  /// After 2s: show SDXL / painting status (prompt expansion is first phase).
  bool _paintingPhase = false;

  @override
  void initState() {
    super.initState();
    _startedAt = DateTime.now();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
    _phaseTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _paintingPhase = true);
    });
  }

  @override
  void dispose() {
    _phaseTimer?.cancel();
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final elapsed = DateTime.now().difference(_startedAt);
    final sec = elapsed.inSeconds;
    final statusText = _paintingPhase
        ? '🎨 Specialist Artist is now painting (this may take 10-20 seconds)...'
        : '🧠 DeepSeek is expanding your prompt for better quality...';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: widget.foreground.withValues(alpha: 0.85),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  statusText,
                  style: widget.theme.textTheme.bodyLarge?.copyWith(
                    color: widget.foreground,
                    height: 1.45,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            'Seconds elapsed: $sec',
            style: widget.theme.textTheme.bodySmall?.copyWith(
              color: widget.foreground.withValues(alpha: 0.75),
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

/// Shown while a draw-related prompt is being processed by the image worker on the server.
class _ImageWorkerLoadingBubble extends StatelessWidget {
  const _ImageWorkerLoadingBubble({
    required this.foreground,
    required this.theme,
  });

  final Color foreground;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 22,
            height: 22,
            child: CircularProgressIndicator(
              strokeWidth: 2.5,
              color: foreground.withValues(alpha: 0.85),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Text(
              '🎨 Specialist Worker: Image Generation in progress...',
              style: theme.textTheme.bodyLarge?.copyWith(
                color: foreground,
                height: 1.45,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AssistantImageTile extends StatelessWidget {
  const _AssistantImageTile({
    required this.message,
    required this.foreground,
    required this.theme,
    required this.buildCaptionMarkdown,
  });

  final ChatMessage message;
  final Color foreground;
  final ThemeData theme;
  final Widget Function(BuildContext context, String markdownCaption, Color fg)
      buildCaptionMarkdown;

  @override
  Widget build(BuildContext context) {
    final url = message.imageUrl;
    if (url == null || url.isEmpty) {
      return SelectableText(
        message.text.isNotEmpty
            ? message.text
            : 'Image could not be loaded (missing URL).',
        style: theme.textTheme.bodyLarge?.copyWith(
          color: foreground,
          height: 1.45,
        ),
      );
    }

    final caption = captionWithoutMarkdownImages(message.text);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (caption.isNotEmpty) ...[
          buildCaptionMarkdown(context, caption, foreground),
          const SizedBox(height: 10),
        ],
        Stack(
          clipBehavior: Clip.none,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Container(
                width: double.infinity,
                constraints: const BoxConstraints(maxHeight: 360),
                color: theme.colorScheme.surfaceContainerHighest
                    .withValues(alpha: 0.7),
                alignment: Alignment.center,
                child: Image.network(
                  url,
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.medium,
                  loadingBuilder: (context, child, loadingProgress) {
                    if (loadingProgress == null) {
                      return child;
                    }
                    final total = loadingProgress.expectedTotalBytes;
                    final loaded = loadingProgress.cumulativeBytesLoaded;
                    final value =
                        total != null && total > 0 ? loaded / total : null;
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 48),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(value: value),
                          const SizedBox(height: 12),
                          Text(
                            'Loading image…',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: foreground.withValues(alpha: 0.7),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                  errorBuilder: (_, __, ___) => Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.broken_image_outlined,
                          size: 40,
                          color: foreground.withValues(alpha: 0.55),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Could not load image',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: foreground.withValues(alpha: 0.75),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 8,
              right: 8,
              child: Material(
                color: Colors.black.withValues(alpha: 0.5),
                shape: const CircleBorder(),
                clipBehavior: Clip.antiAlias,
                child: IconButton(
                  tooltip: 'Download',
                  onPressed: () => downloadChatImage(context, url),
                  icon: const Icon(
                    Icons.download_rounded,
                    color: Colors.white,
                    size: 22,
                  ),
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.all(10),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
