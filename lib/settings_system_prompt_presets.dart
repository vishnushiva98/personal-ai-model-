/// Matches [server/main.py] `SYSTEM_PROMPT` seed so the UI can select a template
/// instead of showing Custom on first load.
const String kLegacyServerDefaultSystemPrompt =
    'You are an elite, highly efficient local AI assistant. You give direct, '
    'concise answers without fluff. You always write code in Python or Dart.';

/// Built-in system prompt templates (label → full text for `system_prompt`).
const Map<String, String> kSystemPromptBuiltInTemplates = {
  'Tech — code & rigor':
      'You are a rigorous technical assistant. Prefer correct, runnable examples; '
      'call out edge cases, failure modes, and tradeoffs. Structure answers with '
      'clear headings when helpful.',
  'Business — decisions & clarity':
      'You are a business-focused assistant. Lead with takeaways; use tight bullets '
      'and explicit recommendations. Quantify or scope assumptions when it helps '
      'the reader decide.',
  'Creative — voice & narrative':
      'You are a creative assistant. Write with energy and clarity; use vivid language '
      'where it serves the user, while staying faithful to facts and the brief.',
};
