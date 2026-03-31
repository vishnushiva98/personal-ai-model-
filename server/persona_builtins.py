"""Built-in persona labels (must stay in sync with Flutter `settings_dropdowns_notifier.dart`)."""

from __future__ import annotations

BUILTIN_AI_ROLES_ORDERED: list[str] = [
    "Full-Stack Engineer",
    "Business Strategist",
    "Script Writer",
]
BUILTIN_AI_DOMAINS_ORDERED: list[str] = [
    "Flutter/FastAPI",
    "Market Research",
    "Content Marketing",
]
BUILTIN_AI_CHARACTERS_ORDERED: list[str] = [
    "No-nonsense/Direct",
    "Persuasive/Polished",
    "Imaginative/Flowery",
]

BUILTIN_AI_ROLES: frozenset[str] = frozenset(BUILTIN_AI_ROLES_ORDERED)
BUILTIN_AI_DOMAINS: frozenset[str] = frozenset(BUILTIN_AI_DOMAINS_ORDERED)
BUILTIN_AI_CHARACTERS: frozenset[str] = frozenset(BUILTIN_AI_CHARACTERS_ORDERED)

# Full template bodies (sync with `lib/settings_system_prompt_presets.dart`).
BUILTIN_SYSTEM_PROMPT_BODIES_ORDERED: list[str] = [
    "You are a rigorous technical assistant. Prefer correct, runnable examples; "
    "call out edge cases, failure modes, and tradeoffs. Structure answers with "
    "clear headings when helpful.",
    "You are a business-focused assistant. Lead with takeaways; use tight bullets "
    "and explicit recommendations. Quantify or scope assumptions when it helps "
    "the reader decide.",
    "You are a creative assistant. Write with energy and clarity; use vivid language "
    "where it serves the user, while staying faithful to facts and the brief.",
]
BUILTIN_SYSTEM_PROMPT_BODIES: frozenset[str] = frozenset(BUILTIN_SYSTEM_PROMPT_BODIES_ORDERED)
