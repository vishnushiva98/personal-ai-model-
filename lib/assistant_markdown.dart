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

/// VS Code–style dark block with a **Copy** toolbar (replaces default `pre` rendering).
class CopyableCodeBlockBuilder extends MarkdownElementBuilder {
  @override
  bool isBlockElement() => true;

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

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Material(
              color: const Color(0xFF2D2D2D),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        (lang != null && lang.isNotEmpty) ? lang : 'code',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFFCCCCCC),
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: raw));
                        if (!context.mounted) return;
                        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                          const SnackBar(
                            content: Text('Code copied'),
                            behavior: SnackBarBehavior.floating,
                            duration: Duration(seconds: 2),
                          ),
                        );
                      },
                      icon: const Icon(Icons.copy_rounded, size: 16),
                      label: const Text('Copy'),
                      style: TextButton.styleFrom(
                        foregroundColor: const Color(0xFF3794FF),
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        minimumSize: const Size(0, 36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            HighlightView(
              raw.replaceAll('\t', '  '),
              language: lang,
              theme: vs2015Theme,
              padding: const EdgeInsets.all(12),
              textStyle: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 13,
                height: 1.4,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
