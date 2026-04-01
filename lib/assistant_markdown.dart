import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_highlight/flutter_highlight.dart';
import 'package:flutter_highlight/themes/vs2015.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:markdown/markdown.dart' as md;

/// Captures chain-of-thought blocks (DeepSeek-R1 / similar) for a collapsible UI.
final List<RegExp> kAssistantReasoningPatterns = [
  RegExp(
    '<' r'think' '>' r'(.*?)' '</' r'think' '>',
    dotAll: true,
  ),
  RegExp(r'```reasoning\s*(.*?)```', dotAll: true),
  RegExp(r'`think`(.*?)`/think`', dotAll: true),
];

class AssistantReasoningSplit {
  const AssistantReasoningSplit({this.reasoning, required this.body});
  final String? reasoning;
  final String body;
}

/// Extract reasoning segments and return markdown body with those blocks removed.
AssistantReasoningSplit splitAssistantReasoning(String text) {
  final buf = StringBuffer();
  var body = text;
  for (final re in kAssistantReasoningPatterns) {
    for (final m in re.allMatches(body)) {
      final inner = m.group(1)?.trim();
      if (inner != null && inner.isNotEmpty) {
        buf.writeln(inner);
      }
    }
    body = body.replaceAll(re, '');
  }
  body = body.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  final r = buf.toString().trim();
  return AssistantReasoningSplit(
    reasoning: r.isEmpty ? null : r,
    body: body,
  );
}

String assistantMarkdownBodyForSpeech(String raw) {
  return splitAssistantReasoning(raw).body;
}

/// Strip embedded markdown images for a short caption above image tiles.
String captionWithoutMarkdownImages(String raw) {
  var s = raw.replaceAll(RegExp(r'!\[[^\]]*\]\([^)]*\)'), '');
  s = s.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  return s;
}

String _collectPreText(md.Node? n) {
  if (n == null) return '';
  if (n is md.Text) return n.text;
  if (n is md.Element) {
    return (n.children ?? [])
        .map(_collectPreText)
        .join();
  }
  return '';
}

String? _preLanguage(md.Element pre) {
  for (final c in pre.children ?? const <md.Node>[]) {
    if (c is md.Element && c.tag == 'code') {
      final cls = c.attributes['class'];
      if (cls != null && cls.startsWith('language-')) {
        return cls.substring('language-'.length).trim();
      }
    }
  }
  return null;
}

/// Fenced Markdown ``` blocks: distinct grey panel, syntax highlight, copy icon (block text only).
class CopyableCodeBlockBuilder extends MarkdownElementBuilder {
  @override
  bool isBlockElement() => true;

  /// When a custom `pre` builder is registered, [MarkdownBuilder.visitText] calls this builder
  /// instead of emitting code text. Returning `null` leaves no widgets under the inner `code`
  /// inline, so `_addAnonymousBlockIfNeeded` never clears `_inlines` and [MarkdownBuilder.build]
  /// asserts `_inlines.isEmpty` (flutter_markdown 0.7.x). A zero-size placeholder flushes that
  /// path; the real block UI comes from [visitElementAfterWithContext].
  @override
  Widget? visitText(md.Text text, TextStyle? preferredStyle) {
    return const SizedBox.shrink();
  }

  static const Color _kPanelBg = Color(0xFF2A2A2D);
  static const Color _kPanelInner = Color(0xFF242428);

  Future<void> _copyBlock(BuildContext context, String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) {
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      const SnackBar(
        content: Text('Copied'),
        behavior: SnackBarBehavior.floating,
        duration: Duration(milliseconds: 1600),
      ),
    );
  }

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    if (element.tag != 'pre') {
      return null;
    }
    final raw = _collectPreText(element).replaceAll(RegExp(r'\n$'), '');
    if (raw.isEmpty) {
      return const SizedBox.shrink();
    }
    final lang = _preLanguage(element);
    final display = raw.replaceAll('\t', '  ');
    final langLabel = lang != null && lang.isNotEmpty;
    // ``` with no language (e.g. Artist expanded prompt) must still use a valid highlighter id.
    final highlightLanguage =
        lang != null && lang.isNotEmpty ? lang : 'plaintext';

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: _kPanelBg,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.08),
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              ColoredBox(
                color: _kPanelInner,
                child: HighlightView(
                  display,
                  language: highlightLanguage,
                  theme: vs2015Theme,
                  padding: EdgeInsets.fromLTRB(
                    12,
                    langLabel ? 36 : 12,
                    48,
                    12,
                  ),
                  textStyle: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 13,
                    height: 1.4,
                  ),
                ),
              ),
              if (langLabel)
                Positioned(
                  top: 8,
                  left: 12,
                  right: 52,
                  child: Text(
                    lang,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.45),
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.35,
                    ),
                  ),
                ),
              Positioned(
                top: 4,
                right: 4,
                child: Material(
                  color: Colors.black.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(8),
                  clipBehavior: Clip.antiAlias,
                  child: IconButton(
                    tooltip: 'Copy',
                    onPressed: () => _copyBlock(context, raw),
                    icon: Icon(
                      Icons.copy_rounded,
                      size: 20,
                      color: Colors.white.withValues(alpha: 0.92),
                    ),
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.all(8),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
