from __future__ import annotations

import subprocess
import sys


def _ensure_db_dependencies() -> None:
    missing: list[str] = []
    try:
        import sqlalchemy  # noqa: F401
    except ImportError:
        missing.append("sqlalchemy")
    try:
        import aiosqlite  # noqa: F401
    except ImportError:
        missing.append("aiosqlite")
    if missing:
        subprocess.check_call([sys.executable, "-m", "pip", "install", *missing])


_ensure_db_dependencies()

import asyncio
import base64
import logging
import os
import time
import secrets
import tempfile
import threading
from contextlib import asynccontextmanager
from datetime import datetime
from pathlib import Path

import httpx
from fastapi import BackgroundTasks, Depends, FastAPI, File, HTTPException, Response, UploadFile
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator
from sqlalchemy import select
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session as OrmSession
from starlette.middleware.cors import CORSMiddleware

from database import Base, engine, get_db, SessionLocal
from migrations import migrate_sqlite_schema
from models import ChatSession, CustomOption, Folder, Message, Setting, SystemSettings
from persona_builtins import (
    BUILTIN_AI_CHARACTERS,
    BUILTIN_AI_CHARACTERS_ORDERED,
    BUILTIN_AI_DOMAINS,
    BUILTIN_AI_DOMAINS_ORDERED,
    BUILTIN_AI_ROLES,
    BUILTIN_AI_ROLES_ORDERED,
    BUILTIN_SYSTEM_PROMPT_BODIES,
    BUILTIN_SYSTEM_PROMPT_BODIES_ORDERED,
)
import rag_memory

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
)
logger = logging.getLogger("ai_assistant")

SYSTEM_PROMPT = (
    "You are an elite, highly efficient local AI assistant. You give direct, "
    "concise answers without fluff. You always write code in Python or Dart."
)

MODE_FLASH_INSTRUCTION = "Be extremely brief."
MODE_BRAIN_INSTRUCTION = "Be helpful and precise."
MODE_ULTIMATE_INSTRUCTION = (
    "You are in Ultimate Mode. Provide a flawless, logically sound, and highly "
    "detailed response. Take all the time you need to think."
)

# Prepended to assistant replies when the user shares an image (vision / llava turn).
VISION_IMAGE_REPLY_PREAMBLE = (
    "I see you've shared an image. Switching to Vision mode to analyze..."
)

# Context window passed to Ollama as options.num_ctx. This is the maximum token
# budget for one generation (system + history + user + assistant in context):
# think of it as the "desk" size for this prompt package—more room fits longer
# threads and file context, at higher RAM use (often discussed as ~16GB-tier when
# pushing ctx alongside model weights).
OLLAMA_NUM_CTX = 8192

SETTINGS_KEY_SYSTEM_PROMPT = "system_prompt"

UPLOAD_DIR = Path(os.environ.get("UPLOAD_DIR", "uploads")).resolve()
OLLAMA_BASE = os.environ.get("OLLAMA_HOST", "http://localhost:11434").rstrip("/")
DEFAULT_MODEL = os.environ.get("OLLAMA_MODEL", "llama3.2")
OLLAMA_MODEL_FLASH = os.environ.get("OLLAMA_MODEL_FLASH", "llama3.2")
OLLAMA_MODEL_BRAIN = os.environ.get("OLLAMA_MODEL_BRAIN", "llama3.2")
OLLAMA_MODEL_ULTIMATE = os.environ.get("OLLAMA_MODEL_ULTIMATE", "deepseek-r1:8b")
# Small/fast model for session auto-title (first turn only), default llama3.2.
OLLAMA_MODEL_SESSION_TITLE = os.environ.get(
    "OLLAMA_MODEL_SESSION_TITLE",
    "llama3.2",
)
# Vision-capable Ollama models (llava, moondream, etc. — user can set OLLAMA_VISION_MODEL=moondream).
OLLAMA_VISION_MODEL = os.environ.get("OLLAMA_VISION_MODEL", "llava")
PUBLIC_BASE_URL = os.environ.get("PUBLIC_BASE_URL", "").rstrip("/")
MAX_UPLOAD_BYTES = int(os.environ.get("MAX_UPLOAD_BYTES", str(50 * 1024 * 1024)))
WHISPER_MODEL_SIZE = os.environ.get("WHISPER_MODEL", "small")
WHISPER_DEVICE = os.environ.get("WHISPER_DEVICE", "cpu")
WHISPER_COMPUTE_TYPE = os.environ.get("WHISPER_COMPUTE_TYPE", "int8")
MAX_SPEECH_AUDIO_BYTES = int(os.environ.get("MAX_SPEECH_AUDIO_BYTES", str(25 * 1024 * 1024)))

# Substrings that suggest a model can take `images` in Ollama chat API.
_VISION_NAME_HINTS = (
    "llava",
    "moondream",
    "bakllava",
    "minicpm",
    "minicpm-v",
    "qwen2-vl",
    "qwen-vl",
    "llama3.2-vision",
    "llama3.1-vision",
    "vision",
    "vl-",
    "-vl",
    "gemma3",
    "granite-vision",
)

_whisper_lock = threading.Lock()
_whisper_model = None


class WhisperNotAvailable(RuntimeError):
    """Raised when faster-whisper cannot be loaded."""

_IMAGE_EXT = frozenset({".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp"})
_PDF_EXT = frozenset({".pdf"})
# Plain-text uploads: read bytes as UTF-8 and inject into the prompt as Context (not vision).
_TEXT_CONTEXT_EXT = frozenset({".txt", ".py", ".csv"})
MAX_CONTEXT_CHARS = int(os.environ.get("MAX_CONTEXT_CHARS", "120000"))

ROLE_USER = "user"
ROLE_ASSISTANT = "assistant"
ROLE_SYSTEM = "system"
CONTEXT_MESSAGE_LIMIT = 5


def _system_prompt_from_db(db: OrmSession) -> str:
    row = db.get(Setting, SETTINGS_KEY_SYSTEM_PROMPT)
    if row is None or not (row.value or "").strip():
        return SYSTEM_PROMPT
    return row.value.strip()


def _seed_default_settings(db: OrmSession) -> None:
    if db.get(Setting, SETTINGS_KEY_SYSTEM_PROMPT) is not None:
        return
    db.add(Setting(key=SETTINGS_KEY_SYSTEM_PROMPT, value=SYSTEM_PROMPT))
    try:
        db.commit()
    except SQLAlchemyError:
        db.rollback()
        logger.exception("Failed to seed default settings")


def _commit_or_http_500(db: OrmSession, label: str) -> None:
    """Commit the ORM session; log and surface HTTP 500 on SQLAlchemy errors."""
    try:
        db.commit()
    except SQLAlchemyError as e:
        logger.exception("SQLAlchemyError on commit (%s): %s", label, e)
        db.rollback()
        raise HTTPException(status_code=500, detail="Database error") from e


def _session_title_from_prompt(prompt: str) -> str:
    line = prompt.strip().split("\n", 1)[0].strip()
    if not line:
        return "New chat"
    return line[:80] if len(line) > 80 else line


def _safe_upload_basename(name: str | None) -> str | None:
    if not name:
        return None
    base = Path(name).name
    if not base or base in (".", ".."):
        return None
    return base


def _attachment_kind(filename: str) -> str:
    suf = Path(filename).suffix.lower()
    if suf in _IMAGE_EXT:
        return "image"
    if suf in _PDF_EXT:
        return "pdf"
    if suf in _TEXT_CONTEXT_EXT:
        return "text_context"
    return "other"


def _read_text_for_context(path: Path, *, max_chars: int) -> str:
    raw = path.read_bytes()
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        text = raw.decode("utf-8", errors="replace")
    if len(text) > max_chars:
        return (
            text[:max_chars]
            + "\n\n[Context truncated — increase MAX_CONTEXT_CHARS if needed.]"
        )
    return text


def _is_likely_vision_model(model_name: str) -> bool:
    n = model_name.strip().lower()
    return any(h in n for h in _VISION_NAME_HINTS)


def _vision_model_for_image(client_model: str | None) -> str:
    """Use client model only if it looks vision-capable; else configured OLLAMA_VISION_MODEL."""
    if client_model and _is_likely_vision_model(client_model):
        return client_model
    return OLLAMA_VISION_MODEL


def _unique_upload_filename(original: str) -> str:
    """Stable extension + short random token to avoid overwrites and path tricks."""
    base = Path(original).name
    if not base or base in (".", ".."):
        raise HTTPException(status_code=400, detail="Invalid filename")
    p = Path(base)
    ext = p.suffix.lower()[:16] if p.suffix else ""
    stem = (p.stem or "file")[:120]
    return f"{stem}_{secrets.token_hex(6)}{ext}"


async def _read_upload_body_limited_async(
    file: UploadFile,
    *,
    max_bytes: int,
) -> bytes:
    chunk = 1024 * 1024
    buf = bytearray()
    while True:
        part = await file.read(chunk)
        if not part:
            break
        buf.extend(part)
        if len(buf) > max_bytes:
            raise HTTPException(
                status_code=413,
                detail=f"File too large (max {max_bytes} bytes)",
            )
    return bytes(buf)


def _upload_public_url(relative_path: str) -> str:
    rel = relative_path if relative_path.startswith("/") else f"/{relative_path}"
    if PUBLIC_BASE_URL:
        return f"{PUBLIC_BASE_URL}{rel}"
    return rel


def _get_whisper_model():
    global _whisper_model
    with _whisper_lock:
        if _whisper_model is None:
            try:
                from faster_whisper import WhisperModel
            except ImportError as e:
                raise WhisperNotAvailable(
                    "faster-whisper is not installed; pip install faster-whisper",
                ) from e
            logger.info(
                "Loading Whisper model size=%s device=%s compute_type=%s",
                WHISPER_MODEL_SIZE,
                WHISPER_DEVICE,
                WHISPER_COMPUTE_TYPE,
            )
            _whisper_model = WhisperModel(
                WHISPER_MODEL_SIZE,
                device=WHISPER_DEVICE,
                compute_type=WHISPER_COMPUTE_TYPE,
            )
        return _whisper_model


def _transcribe_file_path(audio_path: str) -> str:
    model = _get_whisper_model()
    segments, _info = model.transcribe(audio_path, beam_size=5)
    parts: list[str] = []
    for seg in segments:
        parts.append(seg.text)
    return "".join(parts).strip()


def _resolve_under_uploads(filename: str) -> Path:
    safe = _safe_upload_basename(filename)
    if not safe:
        raise HTTPException(status_code=400, detail="Invalid attachment filename")
    path = (UPLOAD_DIR / safe).resolve()
    root = UPLOAD_DIR.resolve()
    try:
        path.relative_to(root)
    except ValueError:
        raise HTTPException(status_code=400, detail="Invalid attachment path")
    if not path.is_file():
        raise HTTPException(
            status_code=400,
            detail="Attachment not found — upload the file first",
        )
    return path


@asynccontextmanager
async def lifespan(app: FastAPI):
    Base.metadata.create_all(bind=engine)
    migrate_sqlite_schema(engine)
    UPLOAD_DIR.mkdir(parents=True, exist_ok=True)
    rag_memory.CHROMA_PATH.mkdir(parents=True, exist_ok=True)
    seed_db = SessionLocal()
    try:
        _seed_default_settings(seed_db)
    finally:
        seed_db.close()
    yield


app = FastAPI(title="AI Assistant server", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)
app.mount("/uploads", StaticFiles(directory=str(UPLOAD_DIR)), name="uploads")


class ChatRequest(BaseModel):
    prompt: str = ""
    model: str | None = None
    session_id: int | None = None
    folder_id: int | None = None
    attachment_filename: str | None = None
    mode: str = Field(default="Brain")

    @field_validator("mode", mode="before")
    @classmethod
    def _normalize_mode(cls, v: object) -> str:
        if v is None:
            return "Brain"
        s = str(v).strip()
        if not s:
            return "Brain"
        key = s.lower()
        if key == "flash":
            return "Flash"
        if key == "ultimate":
            return "Ultimate"
        if key == "brain":
            return "Brain"
        return "Brain"


class ChatResponse(BaseModel):
    response: str
    model: str
    session_id: int
    used_mode: str
    generation_duration: float


class SessionOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: int
    title: str
    created_at: datetime
    folder_id: int | None = None


class MessageOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: int
    session_id: int
    role: str
    content: str
    timestamp: datetime
    attachment_path: str | None = None
    file_path: str | None = None
    used_mode: str | None = None
    generation_duration: float | None = None

    @model_validator(mode="after")
    def _mirror_attachment_to_file_path(self) -> MessageOut:
        if self.file_path is None:
            self.file_path = self.attachment_path
        return self


class FolderCreate(BaseModel):
    name: str = Field(..., min_length=1, max_length=255)


class FolderOut(BaseModel):
    id: int
    name: str
    sessions: list[SessionOut]


class FoldersTreeOut(BaseModel):
    folders: list[FolderOut]
    unfiled_sessions: list[SessionOut]


class MoveSessionBody(BaseModel):
    folder_id: int | None = None


class SessionPatchBody(BaseModel):
    title: str = Field(..., min_length=1, max_length=255)


class SettingsFullOut(BaseModel):
    """Combined system prompt (key/value store) + persona row id=1."""

    system_prompt: str
    ai_name: str
    ai_role: str
    ai_domain: str
    ai_character: str
    strict_mode: bool
    expertise_level: int
    temperature: float
    last_used_mode: str


class SettingsPutBody(BaseModel):
    system_prompt: str = Field(..., min_length=1, max_length=32000)
    ai_name: str = Field(..., max_length=255)
    ai_role: str = Field(..., max_length=255)
    ai_domain: str = Field(..., max_length=255)
    ai_character: str = Field(..., max_length=255)
    strict_mode: bool = False
    expertise_level: int = Field(default=5, ge=1, le=10)
    temperature: float = Field(default=0.7, ge=0.0, le=2.0)
    # Omit when client does not manage chat mode (preserves DB value).
    last_used_mode: str | None = Field(default=None, max_length=32)


class LastUsedModeBody(BaseModel):
    last_used_mode: str = Field(..., min_length=1, max_length=32)


class WarmupBody(BaseModel):
    mode: str = Field(..., min_length=1, max_length=32)


class SettingsOptionsOut(BaseModel):
    """Built-in defaults plus values saved in `custom_options` (per-type merged)."""

    roles: list[str]
    domains: list[str]
    characters: list[str]
    system_prompt_bodies: list[str]


MAX_CUSTOM_OPTIONS_PER_TYPE = int(os.environ.get("MAX_CUSTOM_OPTIONS_PER_TYPE", "48"))


def _trim_custom_options_cap(db: OrmSession, kind: str) -> None:
    ids = list(
        db.scalars(
            select(CustomOption.id)
            .where(CustomOption.option_type == kind)
            .order_by(CustomOption.id.desc())
        ).all()
    )
    for oid in ids[MAX_CUSTOM_OPTIONS_PER_TYPE:]:
        row = db.get(CustomOption, oid)
        if row is not None:
            db.delete(row)


def _remember_custom_option(
    db: OrmSession,
    kind: str,
    value: str,
    builtins: frozenset[str],
) -> None:
    v = value.strip()
    if not v or v in builtins:
        return
    exists = db.scalar(
        select(CustomOption.id).where(
            CustomOption.option_type == kind,
            CustomOption.value == v,
        )
    )
    if exists is not None:
        return
    db.add(CustomOption(option_type=kind, value=v))
    _trim_custom_options_cap(db, kind)


def _merge_builtin_and_custom(
    db: OrmSession,
    kind: str,
    builtins_ordered: list[str],
) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for b in builtins_ordered:
        if b not in seen:
            seen.add(b)
            out.append(b)
    rows = db.scalars(
        select(CustomOption.value)
        .where(CustomOption.option_type == kind)
        .order_by(CustomOption.id.desc())
    ).all()
    for val in rows:
        if val not in seen:
            seen.add(val)
            out.append(val)
    return out


def _merged_system_prompt_bodies_for_options(db: OrmSession) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for b in BUILTIN_SYSTEM_PROMPT_BODIES_ORDERED:
        if b not in seen:
            seen.add(b)
            out.append(b)
    rows = db.scalars(
        select(CustomOption.value)
        .where(CustomOption.option_type == "system_prompt")
        .order_by(CustomOption.id.desc())
    ).all()
    for val in rows:
        if val not in seen:
            seen.add(val)
            out.append(val)
    return out


def _persist_custom_options_after_save(
    db: OrmSession,
    *,
    ai_role: str,
    ai_domain: str,
    ai_character: str,
    system_prompt: str,
) -> None:
    _remember_custom_option(db, "role", ai_role, BUILTIN_AI_ROLES)
    _remember_custom_option(db, "domain", ai_domain, BUILTIN_AI_DOMAINS)
    _remember_custom_option(db, "character", ai_character, BUILTIN_AI_CHARACTERS)
    _remember_custom_option(db, "system_prompt", system_prompt, BUILTIN_SYSTEM_PROMPT_BODIES)


def _normalize_last_used_mode(raw: str | None) -> str:
    key = (raw or "").strip().lower()
    if key == "flash":
        return "flash"
    if key == "ultimate":
        return "ultimate"
    if key == "brain":
        return "brain"
    return "ultimate"


def _sync_response_style_column(row: SystemSettings) -> None:
    """Keep legacy response_style in sync (64-char cap) for old readers."""
    ac = (row.ai_character or "").strip() or "No-nonsense/Direct"
    row.response_style = ac[:64]


def _get_system_settings_singleton(db: OrmSession) -> SystemSettings:
    """Always use SystemSettings id=1; migrate a legacy first row if needed."""
    row = db.get(SystemSettings, 1)
    if row is not None:
        return row
    orphan = db.scalars(select(SystemSettings).limit(1)).first()
    if orphan is not None:
        ch = getattr(orphan, "ai_character", None) or orphan.response_style
        _lu = getattr(orphan, "last_used_mode", None)
        row = SystemSettings(
            id=1,
            ai_name=orphan.ai_name,
            ai_role=orphan.ai_role,
            ai_domain=orphan.ai_domain,
            response_style=orphan.response_style,
            ai_character=ch if isinstance(ch, str) and ch.strip() else "No-nonsense/Direct",
            temperature=orphan.temperature,
            strict_mode=bool(getattr(orphan, "strict_mode", False)),
            expertise_level=int(getattr(orphan, "expertise_level", 5) or 5),
            last_used_mode=(
                _normalize_last_used_mode(str(_lu))
                if isinstance(_lu, str) and _lu.strip()
                else "ultimate"
            ),
        )
        db.delete(orphan)
        db.add(row)
        _commit_or_http_500(db, "migrate system_settings to id=1")
        db.refresh(row)
        _sync_response_style_column(row)
        _commit_or_http_500(db, "sync response_style after migrate")
        db.refresh(row)
        return row
    row = SystemSettings(id=1)
    db.add(row)
    _commit_or_http_500(db, "seed system_settings id=1")
    db.refresh(row)
    return row


def _master_system_prompt(row: SystemSettings) -> str:
    """First system message: persona from DB + optional strict / expertise boosters."""
    base = (
        f"You are {row.ai_name}, acting as a {row.ai_role} with expertise in "
        f"{row.ai_domain}. Your character is {row.ai_character}. "
        "Always provide efficient, loophole-free results based on these traits."
    )
    parts: list[str] = [base]
    if row.strict_mode:
        parts.append("Only answer using provided context; do not guess.")
    level = max(1, min(10, int(row.expertise_level or 5)))
    if level > 8:
        parts.append(
            "Use advanced technical terminology and skip basic explanations."
        )
    return "\n\n".join(parts)


def _ollama_chat_options(*, temperature: float) -> dict[str, float | int]:
    """Ollama request options: context window + sampling temperature from SystemSettings."""
    t = max(0.0, min(2.0, float(temperature)))
    return {"num_ctx": OLLAMA_NUM_CTX, "temperature": t}


def _post_ollama_chat(
    model: str,
    messages: list[dict],
    *,
    temperature: float,
) -> str:
    """Non-streaming Ollama /api/chat; returns assistant text or raises HTTPException.

    httpx timeout is disabled (None) so slow reasoning models (e.g. deepseek-r1)
    are not cut off mid-response. To cap wait time, use e.g.
    ``httpx.Client(timeout=httpx.Timeout(300.0))`` instead.
    """
    url = f"{OLLAMA_BASE}/api/chat"
    payload: dict = {
        "model": model,
        "messages": messages,
        "stream": False,
        "options": _ollama_chat_options(temperature=temperature),
    }
    try:
        with httpx.Client(timeout=None) as client:
            r = client.post(url, json=payload)
    except httpx.RequestError as e:
        raise HTTPException(
            status_code=502,
            detail=f"Could not reach Ollama at {OLLAMA_BASE}: {e}",
        ) from e

    if r.status_code != 200:
        raise HTTPException(
            status_code=502,
            detail=f"Ollama error {r.status_code}: {r.text}",
        )

    data = r.json()
    message = data.get("message")
    if not isinstance(message, dict):
        raise HTTPException(status_code=502, detail="Unexpected Ollama chat response")
    text = message.get("content")
    if not isinstance(text, str):
        raise HTTPException(status_code=502, detail="Unexpected Ollama chat response")
    return text


def _post_ollama_generate_text(
    model: str,
    prompt: str,
    *,
    temperature: float,
    num_predict: int,
) -> str:
    """Single-string completion via ``/api/generate`` (for short utility outputs)."""
    url = f"{OLLAMA_BASE}/api/generate"
    payload: dict = {
        "model": model,
        "prompt": prompt,
        "stream": False,
        "options": {
            "temperature": max(0.0, min(2.0, float(temperature))),
            "num_predict": int(num_predict),
        },
    }
    try:
        with httpx.Client(timeout=httpx.Timeout(60.0)) as client:
            r = client.post(url, json=payload)
    except httpx.RequestError as e:
        logger.warning("Ollama generate (session title): request error: %s", e)
        return ""
    if r.status_code != 200:
        logger.warning(
            "Ollama generate (session title) status=%s body=%s",
            r.status_code,
            (r.text or "")[:300],
        )
        return ""
    data = r.json()
    t = data.get("response")
    return t if isinstance(t, str) else ""


def _normalize_three_word_title(raw: str) -> str | None:
    cleaned = raw.strip().strip('"').strip("'")
    cleaned = " ".join(cleaned.split())
    if not cleaned:
        return None
    words = cleaned.split()[:3]
    title = " ".join(words)
    return title[:255] if title else None


def _llm_session_title_from_user_message(user_message: str) -> str | None:
    msg = user_message.strip()
    if not msg:
        return None
    prompt = (
        "Reply with EXACTLY three English words only (a short chat title). "
        "No punctuation, no quotes, no newlines, no explanation.\n\n"
        f"User message:\n{msg[:2500]}"
    )
    raw = _post_ollama_generate_text(
        OLLAMA_MODEL_SESSION_TITLE,
        prompt,
        temperature=0.25,
        num_predict=32,
    )
    return _normalize_three_word_title(raw)


def _bg_auto_name_session(session_id: int, user_text: str) -> None:
    """Background: set session title from first user message (llama3.2 three-word title)."""
    db = SessionLocal()
    try:
        row = db.get(ChatSession, session_id)
        if row is None:
            return
        title = _llm_session_title_from_user_message(user_text)
        if not title:
            return
        row.title = title
        db.commit()
        logger.info("Auto-titled session id=%s as %r", session_id, title)
    except Exception:
        logger.exception("Auto-title failed for session_id=%s", session_id)
        db.rollback()
    finally:
        db.close()


def _thinking_mode_key(mode: str) -> str:
    key = (mode or "").strip().lower()
    if key == "flash":
        return "flash"
    if key == "ultimate":
        return "ultimate"
    return "brain"


def _model_for_thinking_mode(mode_key: str) -> str:
    if mode_key == "flash":
        return OLLAMA_MODEL_FLASH
    if mode_key == "ultimate":
        return OLLAMA_MODEL_ULTIMATE
    return OLLAMA_MODEL_BRAIN


def _ollama_warmup(model: str, *, temperature: float) -> None:
    """Load the model into Ollama: ``/api/show`` then a minimal ``/api/generate``.

    An empty (or whitespace-only) prompt with ``num_predict: 1`` touches the
    inference path so the user's next real ``/api/chat`` is not blocked on load.
    """
    timeout = httpx.Timeout(180.0)
    show_url = f"{OLLAMA_BASE}/api/show"
    generate_url = f"{OLLAMA_BASE}/api/generate"
    t = max(0.0, min(2.0, float(temperature)))
    gen_opts: dict[str, float | int] = {"num_predict": 1, "temperature": t}

    try:
        with httpx.Client(timeout=timeout) as client:
            r_show = client.post(show_url, json={"name": model})
            if r_show.status_code != 200:
                logger.warning(
                    "Ollama warmup /api/show model=%s status=%s body=%s",
                    model,
                    r_show.status_code,
                    (r_show.text or "")[:400],
                )

            r_gen = client.post(
                generate_url,
                json={
                    "model": model,
                    "prompt": "",
                    "stream": False,
                    "options": gen_opts,
                },
            )
            if r_gen.status_code != 200:
                r_gen = client.post(
                    generate_url,
                    json={
                        "model": model,
                        "prompt": " ",
                        "stream": False,
                        "options": gen_opts,
                    },
                )
    except httpx.RequestError as e:
        raise HTTPException(
            status_code=502,
            detail=f"Could not reach Ollama at {OLLAMA_BASE}: {e}",
        ) from e

    if r_gen.status_code != 200:
        raise HTTPException(
            status_code=502,
            detail=f"Ollama /api/generate error {r_gen.status_code}: {r_gen.text}",
        )


def _last_messages_for_context(db: OrmSession, session_id: int, *, limit: int) -> list[Message]:
    stmt = (
        select(Message)
        .where(Message.session_id == session_id)
        .order_by(Message.id.desc())
        .limit(limit)
    )
    rows = list(db.scalars(stmt).all())
    rows.reverse()
    return rows


def _sessions_for_folder(db: OrmSession, folder_id: int) -> list[ChatSession]:
    stmt = (
        select(ChatSession)
        .where(ChatSession.folder_id == folder_id)
        .order_by(ChatSession.created_at.desc())
    )
    return list(db.scalars(stmt).all())


def get_folders_tree(db: OrmSession) -> FoldersTreeOut:
    """User folders with nested sessions, plus unfiled_sessions (folder_id IS NULL)."""
    folder_rows = list(db.scalars(select(Folder).order_by(Folder.name.asc())).all())
    folders_out = [
        FolderOut(
            id=f.id,
            name=f.name,
            sessions=[SessionOut.model_validate(s) for s in _sessions_for_folder(db, f.id)],
        )
        for f in folder_rows
    ]
    unfiled_stmt = (
        select(ChatSession)
        .where(ChatSession.folder_id.is_(None))
        .order_by(ChatSession.created_at.desc())
    )
    unfiled = list(db.scalars(unfiled_stmt).all())
    n_folders = len(folders_out)
    n_unfiled = len(unfiled)
    print(f"[get_folders_tree] folders={n_folders} unfiled_sessions={n_unfiled}")
    logger.info(
        "get_folders_tree: %d folders, %d unfiled sessions",
        n_folders,
        n_unfiled,
    )
    return FoldersTreeOut(
        folders=folders_out,
        unfiled_sessions=[SessionOut.model_validate(s) for s in unfiled],
    )


@app.post("/upload")
async def upload(file: UploadFile = File(...)) -> dict[str, str]:
    if not file.filename:
        raise HTTPException(status_code=400, detail="Missing filename")

    stored_name = _unique_upload_filename(file.filename)
    dest = (UPLOAD_DIR / stored_name).resolve()
    root = UPLOAD_DIR.resolve()
    try:
        dest.relative_to(root)
    except ValueError:
        raise HTTPException(status_code=400, detail="Invalid upload path")

    try:
        content = await _read_upload_body_limited_async(
            file,
            max_bytes=MAX_UPLOAD_BYTES,
        )
        dest.write_bytes(content)
    except OSError as e:
        raise HTTPException(status_code=500, detail=f"Failed to save file: {e}") from e
    finally:
        await file.close()

    relative_url = f"/uploads/{stored_name}"
    logger.info(
        "Saved upload %s (%d bytes) -> %s",
        stored_name,
        len(content),
        dest,
    )
    if rag_memory.should_rag_index(stored_name):
        asyncio.create_task(
            asyncio.to_thread(rag_memory.safe_index_file, dest, stored_name)
        )
    return {
        "filename": stored_name,
        "path": str(dest),
        "url": _upload_public_url(relative_url),
    }


@app.post("/speech-to-text")
async def speech_to_text(file: UploadFile = File(...)) -> dict[str, str]:
    if not file.filename:
        raise HTTPException(status_code=400, detail="Missing audio filename")

    suffix = Path(file.filename).suffix.lower() or ".webm"
    if suffix not in (
        ".wav",
        ".webm",
        ".mp3",
        ".m4a",
        ".mp4",
        ".ogg",
        ".opus",
        ".flac",
    ):
        suffix = ".webm"

    try:
        raw = await _read_upload_body_limited_async(
            file,
            max_bytes=MAX_SPEECH_AUDIO_BYTES,
        )
    finally:
        await file.close()

    if not raw:
        raise HTTPException(status_code=400, detail="Empty audio payload")

    tmp: str | None = None
    try:
        fd, tmp = tempfile.mkstemp(suffix=suffix, prefix="stt_")
        os.close(fd)
        Path(tmp).write_bytes(raw)
        loop = asyncio.get_running_loop()
        text = await loop.run_in_executor(None, _transcribe_file_path, tmp)
    except WhisperNotAvailable as e:
        raise HTTPException(status_code=501, detail=str(e)) from e
    except HTTPException:
        raise
    except Exception as e:
        logger.exception("speech-to-text failed: %s", e)
        raise HTTPException(
            status_code=500,
            detail=f"Transcription failed: {e}",
        ) from e
    finally:
        if tmp:
            Path(tmp).unlink(missing_ok=True)

    return {"text": text}


@app.get("/settings/options", response_model=SettingsOptionsOut)
def get_settings_options(db: OrmSession = Depends(get_db)) -> SettingsOptionsOut:
    return SettingsOptionsOut(
        roles=_merge_builtin_and_custom(db, "role", BUILTIN_AI_ROLES_ORDERED),
        domains=_merge_builtin_and_custom(db, "domain", BUILTIN_AI_DOMAINS_ORDERED),
        characters=_merge_builtin_and_custom(
            db,
            "character",
            BUILTIN_AI_CHARACTERS_ORDERED,
        ),
        system_prompt_bodies=_merged_system_prompt_bodies_for_options(db),
    )


@app.get("/settings", response_model=SettingsFullOut)
def get_settings(db: OrmSession = Depends(get_db)) -> SettingsFullOut:
    persona = _get_system_settings_singleton(db)
    return SettingsFullOut(
        system_prompt=_system_prompt_from_db(db),
        ai_name=persona.ai_name,
        ai_role=persona.ai_role,
        ai_domain=persona.ai_domain,
        ai_character=persona.ai_character,
        strict_mode=bool(persona.strict_mode),
        expertise_level=int(persona.expertise_level),
        temperature=float(persona.temperature),
        last_used_mode=_normalize_last_used_mode(persona.last_used_mode),
    )


@app.patch("/settings/last-used-mode")
def patch_last_used_mode(
    body: LastUsedModeBody,
    db: OrmSession = Depends(get_db),
) -> dict[str, str]:
    persona = _get_system_settings_singleton(db)
    persona.last_used_mode = _normalize_last_used_mode(body.last_used_mode)
    _commit_or_http_500(db, "patch_last_used_mode")
    db.refresh(persona)
    return {"last_used_mode": _normalize_last_used_mode(persona.last_used_mode)}


@app.post("/warmup")
def post_warmup(
    body: WarmupBody,
    db: OrmSession = Depends(get_db),
) -> dict[str, str]:
    """Prime Ollama for ``mode`` (Llama for flash/brain, DeepSeek for ultimate)."""
    mode_key = _thinking_mode_key(body.mode)
    model = _model_for_thinking_mode(mode_key)
    sys_settings = _get_system_settings_singleton(db)
    temperature = float(sys_settings.temperature)
    try:
        _ollama_warmup(model, temperature=temperature)
    except HTTPException as exc:
        logger.warning("POST /warmup model=%s: %s", model, exc.detail)
        return {
            "status": "skipped",
            "model": model,
            "detail": str(exc.detail),
        }
    logger.info("POST /warmup ok model=%s", model)
    return {"status": "ok", "model": model}


@app.put("/settings", response_model=SettingsFullOut)
def put_settings(
    body: SettingsPutBody,
    db: OrmSession = Depends(get_db),
) -> SettingsFullOut:
    text = body.system_prompt.strip()
    if not text:
        raise HTTPException(status_code=400, detail="system_prompt cannot be empty")
    prompt_row = db.get(Setting, SETTINGS_KEY_SYSTEM_PROMPT)
    if prompt_row is None:
        prompt_row = Setting(key=SETTINGS_KEY_SYSTEM_PROMPT, value=text)
        db.add(prompt_row)
    else:
        prompt_row.value = text

    persona = _get_system_settings_singleton(db)
    persona.ai_name = body.ai_name.strip()
    persona.ai_role = body.ai_role.strip()
    persona.ai_domain = body.ai_domain.strip()
    persona.ai_character = body.ai_character.strip() or "No-nonsense/Direct"
    persona.strict_mode = body.strict_mode
    persona.expertise_level = body.expertise_level
    persona.temperature = body.temperature
    if body.last_used_mode is not None:
        persona.last_used_mode = _normalize_last_used_mode(body.last_used_mode)
    _sync_response_style_column(persona)

    _persist_custom_options_after_save(
        db,
        ai_role=persona.ai_role,
        ai_domain=persona.ai_domain,
        ai_character=persona.ai_character,
        system_prompt=text,
    )

    _commit_or_http_500(db, "put_settings persona+prompt")
    db.refresh(prompt_row)
    db.refresh(persona)
    return SettingsFullOut(
        system_prompt=prompt_row.value,
        ai_name=persona.ai_name,
        ai_role=persona.ai_role,
        ai_domain=persona.ai_domain,
        ai_character=persona.ai_character,
        strict_mode=bool(persona.strict_mode),
        expertise_level=int(persona.expertise_level),
        temperature=float(persona.temperature),
        last_used_mode=_normalize_last_used_mode(persona.last_used_mode),
    )


@app.post("/folders", response_model=FolderOut)
def create_folder(body: FolderCreate, db: OrmSession = Depends(get_db)) -> FolderOut:
    name = body.name.strip()
    if not name:
        raise HTTPException(status_code=400, detail="Folder name cannot be empty")
    folder = Folder(name=name)
    db.add(folder)
    _commit_or_http_500(db, "create_folder")
    db.refresh(folder)
    return FolderOut(id=folder.id, name=folder.name, sessions=[])


@app.get("/folders", response_model=FoldersTreeOut)
def list_folders(db: OrmSession = Depends(get_db)) -> FoldersTreeOut:
    logger.info("Incoming request: GET /folders")
    return get_folders_tree(db)


@app.get("/sessions", response_model=list[SessionOut])
def list_sessions(db: OrmSession = Depends(get_db)) -> list[ChatSession]:
    logger.info("Incoming request: GET /sessions")
    stmt = select(ChatSession).order_by(ChatSession.created_at.desc())
    return list(db.scalars(stmt).all())


@app.get("/sessions/{session_id}/messages", response_model=list[MessageOut])
def get_session_messages(
    session_id: int,
    db: OrmSession = Depends(get_db),
) -> list[Message]:
    session = db.get(ChatSession, session_id)
    if session is None:
        raise HTTPException(status_code=404, detail="Session not found")
    stmt = (
        select(Message)
        .where(Message.session_id == session_id)
        .order_by(Message.id.asc())
    )
    return list(db.scalars(stmt).all())


@app.patch("/sessions/{session_id}/move", response_model=SessionOut)
def move_session(
    session_id: int,
    body: MoveSessionBody,
    db: OrmSession = Depends(get_db),
) -> ChatSession:
    session = db.get(ChatSession, session_id)
    if session is None:
        raise HTTPException(status_code=404, detail="Session not found")
    if body.folder_id is not None:
        folder = db.get(Folder, body.folder_id)
        if folder is None:
            raise HTTPException(status_code=404, detail="Folder not found")
    session.folder_id = body.folder_id
    _commit_or_http_500(db, "move_session")
    db.refresh(session)
    return session


@app.patch("/sessions/{session_id}", response_model=SessionOut)
def patch_session(
    session_id: int,
    body: SessionPatchBody,
    db: OrmSession = Depends(get_db),
) -> ChatSession:
    session = db.get(ChatSession, session_id)
    if session is None:
        raise HTTPException(status_code=404, detail="Session not found")
    title = body.title.strip()
    if not title:
        raise HTTPException(status_code=400, detail="Title cannot be empty")
    session.title = title[:255]
    _commit_or_http_500(db, "patch_session")
    db.refresh(session)
    return session


@app.delete("/sessions/{session_id}", status_code=204)
def delete_session(
    session_id: int,
    db: OrmSession = Depends(get_db),
) -> Response:
    session = db.get(ChatSession, session_id)
    if session is None:
        raise HTTPException(status_code=404, detail="Session not found")
    db.delete(session)
    _commit_or_http_500(db, "delete_session")
    return Response(status_code=204)


@app.post("/chat", response_model=ChatResponse)
def chat(
    body: ChatRequest,
    background_tasks: BackgroundTasks,
    db: OrmSession = Depends(get_db),
) -> ChatResponse:
    attachment_stored = _safe_upload_basename(body.attachment_filename)
    if not body.prompt.strip() and not attachment_stored:
        raise HTTPException(
            status_code=400,
            detail="Either prompt or attachment_filename is required",
        )

    logger.info(
        "Incoming request: POST /chat (client session_id=%r, prompt_len=%d, attachment=%r, mode=%r)",
        body.session_id,
        len(body.prompt),
        attachment_stored,
        body.mode,
    )

    stored_user_content = body.prompt.strip()
    image_b64: str | None = None
    model = body.model or DEFAULT_MODEL

    if attachment_stored:
        path = _resolve_under_uploads(attachment_stored)
        kind = _attachment_kind(attachment_stored)
        if kind == "image":
            image_b64 = base64.standard_b64encode(path.read_bytes()).decode("ascii")
            if not stored_user_content:
                stored_user_content = "Describe this image."
            # Vision turn: llava (or OLLAMA_VISION_MODEL / client vision model), never a plain text LLM.
            model = _vision_model_for_image(body.model)
            logger.info("/chat vision turn model=%s attachment=%s", model, attachment_stored)
        elif kind == "text_context":
            # Text/code/csv: inject file body into the user message; use default text model (e.g. llama3.2).
            extracted = _read_text_for_context(path, max_chars=MAX_CONTEXT_CHARS)
            ctx_block = (
                f"--- Context (from `{attachment_stored}`) ---\n{extracted}"
            )
            if stored_user_content:
                stored_user_content = f"{stored_user_content}\n\n{ctx_block}"
            else:
                stored_user_content = (
                    "Use the following context to answer.\n\n" + ctx_block
                )
            model = body.model or DEFAULT_MODEL
            logger.info(
                "/chat text_context model=%s attachment=%s context_chars=%d",
                model,
                attachment_stored,
                len(extracted),
            )
        elif kind == "pdf":
            if not stored_user_content:
                stored_user_content = (
                    "I've attached a PDF. Summarize or help with questions "
                    f"about the file `{attachment_stored}` (path saved on server)."
                )
            model = body.model or DEFAULT_MODEL
        else:
            if not stored_user_content:
                stored_user_content = f"See attached file: {attachment_stored}"
            model = body.model or DEFAULT_MODEL

    mode_key = _thinking_mode_key(body.mode)
    # Per-mode text models (vision turns keep the vision-capable model above).
    if image_b64 is None:
        model = _model_for_thinking_mode(mode_key)

    if body.session_id is not None:
        logger.info("/chat using existing session_id from client: %s", body.session_id)
        session = db.get(ChatSession, body.session_id)
        if session is None:
            raise HTTPException(status_code=404, detail="Session not found")
    else:
        logger.info("/chat creating new session (client session_id is null)")
        new_folder_id = body.folder_id
        if new_folder_id is not None:
            folder = db.get(Folder, new_folder_id)
            if folder is None:
                raise HTTPException(status_code=404, detail="Folder not found")
        session = ChatSession(
            title=_session_title_from_prompt(stored_user_content),
            folder_id=new_folder_id,
        )
        db.add(session)
        _commit_or_http_500(db, "chat new session row")
        db.refresh(session)
        logger.info("/chat new session persisted with id=%s", session.id)

    logger.info(
        "/chat resolved internal session_id=%s (continuing conversation in DB)",
        session.id,
    )

    prior = _last_messages_for_context(db, session.id, limit=CONTEXT_MESSAGE_LIMIT)
    sys_settings = _get_system_settings_singleton(db)
    master_system = _master_system_prompt(sys_settings)

    system_injection = _system_prompt_from_db(db)
    rag_query = body.prompt.strip()
    if not rag_query:
        rag_query = (stored_user_content or "").strip()[:12000]
    rag_context = rag_memory.retrieve_context(rag_query, k=rag_memory.RAG_TOP_K)
    if rag_context:
        system_injection = (
            f"{system_injection}\n\n"
            f"--- Context (retrieved memory) ---\n{rag_context}"
        )

    if mode_key == "flash":
        system_injection = f"{system_injection}\n\n{MODE_FLASH_INSTRUCTION}"
    elif mode_key == "brain":
        system_injection = f"{system_injection}\n\n{MODE_BRAIN_INSTRUCTION}"
    elif mode_key == "ultimate":
        system_injection = f"{system_injection}\n\n{MODE_ULTIMATE_INSTRUCTION}"

    history_messages: list[dict] = [
        {"role": m.role, "content": m.content}
        for m in prior
        if m.role in (ROLE_USER, ROLE_ASSISTANT)
    ]
    user_payload: dict = {"role": ROLE_USER, "content": stored_user_content}
    if image_b64 is not None:
        user_payload["images"] = [image_b64]

    system_msg = {"role": ROLE_SYSTEM, "content": system_injection}
    ollama_messages: list[dict] = [
        {"role": ROLE_SYSTEM, "content": master_system},
        system_msg,
        *history_messages,
        user_payload,
    ]
    gen_t0 = time.perf_counter()
    text = _post_ollama_chat(
        model,
        ollama_messages,
        temperature=sys_settings.temperature,
    )
    generation_duration = round(time.perf_counter() - gen_t0, 6)
    if mode_key == "ultimate":
        logger.info("/chat mode=ultimate: single Ollama call done (len=%d)", len(text))

    if image_b64 is not None:
        rest = text.lstrip()
        if not rest.startswith(VISION_IMAGE_REPLY_PREAMBLE):
            text = f"{VISION_IMAGE_REPLY_PREAMBLE}\n\n{rest}"

    user_msg = Message(
        session_id=session.id,
        role=ROLE_USER,
        content=stored_user_content,
        attachment_path=attachment_stored,
    )
    assistant_msg = Message(
        session_id=session.id,
        role=ROLE_ASSISTANT,
        content=text,
        used_mode=mode_key,
        generation_duration=generation_duration,
    )
    db.add(user_msg)
    db.add(assistant_msg)
    _commit_or_http_500(db, "chat save user+assistant messages")
    logger.info(
        "Successfully saved user and assistant messages to DB for session_id=%s",
        session.id,
    )

    if len(prior) == 0:
        background_tasks.add_task(_bg_auto_name_session, session.id, stored_user_content)

    return ChatResponse(
        response=text,
        model=model,
        session_id=session.id,
        used_mode=mode_key,
        generation_duration=generation_duration,
    )


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=8000)
