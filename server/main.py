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
import json
import logging
import os
import re
import time
import secrets
import tempfile
import threading
import uuid
from contextlib import asynccontextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Literal, NamedTuple

import httpx
from fastapi import BackgroundTasks, Depends, FastAPI, File, HTTPException, Request, Response, UploadFile
from fastapi.responses import StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator
from sqlalchemy import select
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session as OrmSession
from starlette.middleware.cors import CORSMiddleware

from database import Base, engine, get_db, SessionLocal
from migrations import migrate_sqlite_schema
from models import (
    ChatSession,
    CustomOption,
    Folder,
    Message,
    Setting,
    SystemSettings,
    ThinkingMode,
)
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

# Lazy-loaded text-to-image pipeline (stabilityai/sdxl-turbo); see [get_image_pipe].
image_pipe = None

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
MODE_ARTIST_INSTRUCTION = (
    "You are in Artist Mode. Prefer vivid, visual language and concrete imagery. "
    "When the user wants art, scenes, or image-generation prompts, give clear, "
    "detail-rich descriptions suitable for text-to-image models."
)
ARTIST_PROMPT_EXPANSION_SYSTEM = (
    "You are a Stable Diffusion prompt engineer. Rewrite the user request into a "
    "highly detailed, 100-word artistic prompt. Use keywords like cinematic lighting, "
    "8k, hyper-realistic, and intricate textures. Output ONLY the rewritten prompt."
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
SERVER_ROOT = Path(__file__).resolve().parent
STATIC_DIR = SERVER_ROOT / "static"
STATIC_IMAGES_DIR = STATIC_DIR / "images"
# Local image generation (SDXL Turbo). Optional: force "cpu" or "cuda".
SDXL_DEVICE = os.environ.get("SDXL_DEVICE", "").strip().lower()
# SDXL Turbo model id for [get_image_pipe] (``torch.float16`` on CUDA).
SDXL_TURBO_MODEL_ID = "stabilityai/sdxl-turbo"
# Declared model name for Artist-mode /chat image responses (SDXL Turbo via diffusers).
CHAT_IMAGE_MODEL_SDXL_TURBO = "Stable-Diffusion-Turbo"
# SDXL-Turbo generation defaults (see [generate_image_task]).
SDXL_TURBO_NUM_INFERENCE_STEPS = 4
# Distilled Turbo models expect CFG ≈ 0; values like 7.5 (normal SDXL) yield burnt / noisy output.
# Override with env ``SDXL_GUIDANCE_SCALE`` only if you switch to a non-Turbo checkpoint.
SDXL_GUIDANCE_SCALE = float(
    (os.environ.get("SDXL_GUIDANCE_SCALE", "0") or "0").strip() or "0"
)
SDXL_NEGATIVE_PROMPT = (
    "blurry, distorted, low quality, bad anatomy, text, watermark, "
    "lowres, error, cropped, worst quality, username"
)
OLLAMA_BASE = os.environ.get("OLLAMA_HOST", "http://localhost:11434").rstrip("/")
DEFAULT_MODEL = os.environ.get("OLLAMA_MODEL", "llama3.2")
OLLAMA_MODEL_FLASH = os.environ.get("OLLAMA_MODEL_FLASH", "llama3.2")
OLLAMA_MODEL_BRAIN = os.environ.get("OLLAMA_MODEL_BRAIN", "llama3.2")
OLLAMA_MODEL_ULTIMATE = os.environ.get("OLLAMA_MODEL_ULTIMATE", "deepseek-r1:8b")
# Fast Ollama model for Artist-mode prompt expansion before SDXL (default: same as Flash).
OLLAMA_MODEL_ARTIST_EXPAND = os.environ.get(
    "OLLAMA_MODEL_ARTIST_EXPAND",
    OLLAMA_MODEL_FLASH,
)
# Small/fast model for session auto-title (first turn only), default llama3.2.
OLLAMA_MODEL_SESSION_TITLE = os.environ.get(
    "OLLAMA_MODEL_SESSION_TITLE",
    "llama3.2",
)
# Vision-capable Ollama models (llava, moondream, etc. — user can set OLLAMA_VISION_MODEL=moondream).
OLLAMA_VISION_MODEL = os.environ.get("OLLAMA_VISION_MODEL", "llava")
# If True (default), unload Ollama-loaded models before SDXL runs — avoids GPU RAM spikes when
# both DeepSeek/LLM and SDXL-Turbo would otherwise overlap (typical 16 GB setups).
OLLAMA_UNLOAD_BEFORE_SDXL = os.environ.get(
    "OLLAMA_UNLOAD_BEFORE_SDXL", "1"
).strip().lower() in ("1", "true", "yes", "on")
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

# Serialize local image generation; initialization uses [_image_pipe_init_lock] inside [get_image_pipe].
_image_gen_lock = threading.Lock()
_image_pipe_init_lock = threading.Lock()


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


# --- Prompt router: local SDXL Turbo image generation (bypasses Ollama) ---
# Matched against the raw user ``prompt`` (not RAG/attachment-injected context) so PDFs
# that mention "draw" don't accidentally trigger generation.

# Whole-word triggers (case-insensitive) — avoids matching "withdraw" via "draw".
_IMAGE_GEN_WORD_TRIGGERS: tuple[str, ...] = (
    "draw",
    "drawing",
    "sketch",
    "redraw",
    "illustrate",
)

# Multi-word / unambiguous phrases (substring match).
_IMAGE_GEN_PHRASE_TRIGGERS: tuple[str, ...] = (
    "generate image",
    "generate images",
    "create image",
    "create images",
    "make a picture",
    "make an image",
    "create a picture",
    "create an image",
    "generate a picture",
    "generate an image",
    "paint a picture",
    "paint me a",
)


def _prompt_requests_local_image(raw_prompt: str) -> bool:
    """True if the message should route to [generate_image_task] instead of Ollama."""
    s = (raw_prompt or "").strip().lower()
    if not s:
        return False
    for w in _IMAGE_GEN_WORD_TRIGGERS:
        if re.search(rf"\b{re.escape(w)}\b", s):
            return True
    for p in _IMAGE_GEN_PHRASE_TRIGGERS:
        if p in s:
            return True
    return False


class LocalImageResult(NamedTuple):
    """Text for the assistant turn (markdown) + canonical static URL path for API clients."""

    assistant_markdown: str
    url_path: str


def get_image_pipe() -> Any:
    """Load and return the shared SDXL-Turbo text-to-image pipeline (CUDA ``float16`` if available).

    Uses ``SDXL_DEVICE`` env when set to ``cpu`` or ``cuda``; otherwise picks CUDA if available.
    Caller should hold [_image_gen_lock] during inference; this function uses [_image_pipe_init_lock]
    only for first-load.
    """
    global image_pipe
    if image_pipe is not None:
        return image_pipe
    with _image_pipe_init_lock:
        if image_pipe is not None:
            return image_pipe
        try:
            import gc

            import torch
            from diffusers import AutoPipelineForText2Image
        except ImportError as e:
            raise HTTPException(
                status_code=503,
                detail="diffusers + torch are required (pip install diffusers torch)",
            ) from e
        if SDXL_DEVICE in ("cpu", "cuda"):
            device = SDXL_DEVICE
        else:
            device = "cuda" if torch.cuda.is_available() else "cpu"
        dtype = torch.float16 if device == "cuda" else torch.float32
        load_kw: dict[str, Any] = {"torch_dtype": dtype}
        if device == "cuda":
            load_kw["variant"] = "fp16"
        gc.collect()
        if device == "cuda":
            torch.cuda.empty_cache()
        logger.info(
            "🎨 Loading Image Worker (SDXL-Turbo) %s device=%s dtype=%s",
            SDXL_TURBO_MODEL_ID,
            device,
            dtype,
        )
        image_pipe = AutoPipelineForText2Image.from_pretrained(
            SDXL_TURBO_MODEL_ID,
            **load_kw,
        ).to(device)
        if device == "cpu":
            image_pipe.enable_attention_slicing()
        return image_pipe


def _ollama_loaded_model_names_sync() -> list[str]:
    """Models currently resident in Ollama (``GET /api/ps``). Empty if Ollama is down or API missing."""
    try:
        with httpx.Client(timeout=10.0) as client:
            r = client.get(f"{OLLAMA_BASE}/api/ps")
    except httpx.RequestError:
        return []
    if r.status_code != 200:
        return []
    try:
        data = r.json()
    except json.JSONDecodeError:
        return []
    raw = data.get("models")
    if not isinstance(raw, list):
        return []
    names: list[str] = []
    for item in raw:
        if not isinstance(item, dict):
            continue
        name = item.get("model") or item.get("name")
        if isinstance(name, str):
            n = name.strip()
            if n and n not in names:
                names.append(n)
    return names


def _ollama_unload_model_via_generate(model: str) -> None:
    """Ask Ollama to release ``model`` after a tiny generation (``keep_alive: 0`` unloads weights)."""
    url = f"{OLLAMA_BASE}/api/generate"
    payload: dict[str, Any] = {
        "model": model,
        "prompt": ".",
        "stream": False,
        "keep_alive": 0,
        "options": {"num_predict": 1},
    }
    try:
        with httpx.Client(timeout=120.0) as client:
            r = client.post(url, json=payload)
    except httpx.RequestError as e:
        logger.warning("Ollama unload: could not reach %s for model=%s: %s", OLLAMA_BASE, model, e)
        return
    if r.status_code != 200:
        logger.warning(
            "Ollama unload: generate(%s) returned %s: %s",
            model,
            r.status_code,
            (r.text or "")[:400],
        )


def free_vram_before_sdxl() -> None:
    """Free CUDA cache and optionally swap Ollama LLMs out before SDXL loads (16 GB / shared VRAM)."""
    import gc as _gc

    _gc.collect()
    try:
        import torch as _torch
    except ImportError:
        _torch = None

    if _torch is not None and _torch.cuda.is_available():
        _torch.cuda.empty_cache()
        _torch.cuda.synchronize()
        logger.info("Freed CUDA allocator cache before local image generation")

    if not OLLAMA_UNLOAD_BEFORE_SDXL:
        return

    loaded = _ollama_loaded_model_names_sync()
    if not loaded:
        logger.debug("Ollama /api/ps: no loaded models (or unreachable); skip LLM unload")
        _gc.collect()
        if _torch is not None and _torch.cuda.is_available():
            _torch.cuda.empty_cache()
        return

    for name in loaded:
        logger.info("Unloading Ollama model from GPU/RAM before SDXL: %s", name)
        _ollama_unload_model_via_generate(name)

    _gc.collect()
    if _torch is not None and _torch.cuda.is_available():
        _torch.cuda.empty_cache()


def generate_image_task(
    prompt: str,
    *,
    public_origin: str | None = None,
    for_artist_mode: bool = False,
) -> LocalImageResult:
    """512×512 PNG using SDXL Turbo (``stabilityai/sdxl-turbo``); file ``static/images/gen_<uuid>.png``.

    Uses ``SDXL_NEGATIVE_PROMPT``, ``SDXL_TURBO_NUM_INFERENCE_STEPS``, and ``SDXL_GUIDANCE_SCALE``
    (Turbo: keep CFG at 0 unless you know the checkpoint needs otherwise). Call sites may expand
    the prompt via Ollama before invoking this. When ``for_artist_mode``, assistant markdown includes
    a fenced code block with the exact prompt (Smart Copy). CUDA cache is cleared after decode.
    """
    text = (prompt or "").strip()
    if not text:
        raise HTTPException(status_code=400, detail="Prompt is empty")

    try:
        import torch
        from PIL import Image
    except ImportError as e:
        raise HTTPException(
            status_code=503,
            detail="PyTorch and Pillow are required for image generation",
        ) from e

    neg_prompt = SDXL_NEGATIVE_PROMPT

    STATIC_IMAGES_DIR.mkdir(parents=True, exist_ok=True)
    fname = f"gen_{uuid.uuid4().hex}.png"
    path = STATIC_IMAGES_DIR / fname

    with _image_gen_lock:
        # LLM + SDXL together often exceed 16 GB VRAM; clear CUDA cache and unload Ollama first.
        free_vram_before_sdxl()
        pipe = get_image_pipe()
        with torch.inference_mode():
            result = pipe(
                prompt=text,
                negative_prompt=neg_prompt,
                height=512,
                width=512,
                num_inference_steps=SDXL_TURBO_NUM_INFERENCE_STEPS,
                guidance_scale=SDXL_GUIDANCE_SCALE,
            )
        image = result.images[0]
        if torch.cuda.is_available():
            torch.cuda.empty_cache()

    if image.size != (512, 512):
        image = image.resize((512, 512), Image.Resampling.LANCZOS)

    image.save(path, format="PNG")

    url_path = f"/static/images/{fname}"
    base = (public_origin or PUBLIC_BASE_URL or "http://127.0.0.1:8000").rstrip("/")
    abs_url = f"{base}{url_path}"
    if for_artist_mode:
        md = (
            "🎨 I've generated that image for you!\n\n"
            f"```\n{text}\n```\n\n"
            f"![Generated image]({abs_url})"
        )
    else:
        md = (
            "🎨 I've generated that image for you!\n\n"
            f"![Generated image]({abs_url})"
        )
    return LocalImageResult(assistant_markdown=md, url_path=url_path)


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
    STATIC_IMAGES_DIR.mkdir(parents=True, exist_ok=True)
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
# ``/static`` is mounted at the bottom of this file (after all routes) to avoid startup ordering issues.


_ALLOWED_CHAT_MODES = frozenset({"flash", "brain", "ultimate", "artist"})


class ChatRequest(BaseModel):
    prompt: str = ""
    model: str | None = None
    session_id: int | None = None
    folder_id: int | None = None
    attachment_filename: str | None = None
    mode: str = Field(
        default="Brain",
        description="Thinking mode: Flash, Brain, Ultimate, or Artist (Artist = SDXL-Turbo, no Ollama).",
    )

    @field_validator("mode", mode="before")
    @classmethod
    def _normalize_mode(cls, v: object) -> str:
        if v is None:
            return "Brain"
        s = str(v).strip()
        if not s:
            return "Brain"
        key = s.lower()
        if key not in _ALLOWED_CHAT_MODES:
            return "Brain"
        if key == "flash":
            return "Flash"
        if key == "ultimate":
            return "Ultimate"
        if key == "artist":
            return "Artist"
        return "Brain"


class ChatImagePayload(BaseModel):
    """Structured image reference for clients (path is under this server, e.g. ``/static/images/...``)."""

    type: Literal["image"] = "image"
    url: str


class ChatResponse(BaseModel):
    """``type`` / ``url`` summarize image turns; ``image`` remains for structured clients."""

    type: Literal["text", "image"] = "text"
    url: str | None = None
    response: str
    model: str
    session_id: int
    used_mode: str
    generation_duration: float
    image: ChatImagePayload | None = None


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
    if key == ThinkingMode.FLASH.value:
        return ThinkingMode.FLASH.value
    if key == ThinkingMode.ULTIMATE.value:
        return ThinkingMode.ULTIMATE.value
    if key == ThinkingMode.BRAIN.value:
        return ThinkingMode.BRAIN.value
    if key == ThinkingMode.ARTIST.value:
        return ThinkingMode.ARTIST.value
    return ThinkingMode.ULTIMATE.value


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
    parts.append(
        "When the user asks for a prompt, code, terminal commands, or specific data, "
        "you MUST enclose the core output inside Markdown code blocks (using triple backticks ```). "
        "Keep conversational filler outside of these blocks."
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


def _strip_outer_markdown_fence(text: str) -> str:
    """If the model wrapped the prompt in a fenced block, keep inner content only."""
    t = text.strip()
    if not t.startswith("```"):
        return t
    lines = t.split("\n")
    if not lines:
        return t
    lines = lines[1:]
    while lines and lines[-1].strip() == "```":
        lines = lines[:-1]
    return "\n".join(lines).strip()


def _normalize_expanded_artist_prompt(raw_ollama: str) -> str:
    """Turn model output into a single clean line/block for SDXL."""
    t = (raw_ollama or "").strip()
    if not t:
        return ""
    if "`</redacted_thinking>`" in t:
        t = t.split("`</redacted_thinking>`", 1)[-1].strip()
    if "</think>" in t:
        t = t.split("</think>", 1)[-1].strip()
    t = _strip_outer_markdown_fence(t)
    return t.strip()


def _expand_artist_prompt_via_ollama(
    user_request: str,
    *,
    temperature: float,
) -> str:
    """Call Ollama once to rewrite the user idea into a rich SDXL prompt."""
    text = (user_request or "").strip()
    if not text:
        return ""
    messages: list[dict] = [
        {"role": ROLE_SYSTEM, "content": ARTIST_PROMPT_EXPANSION_SYSTEM},
        {"role": ROLE_USER, "content": text},
    ]
    raw = _post_ollama_chat(
        OLLAMA_MODEL_ARTIST_EXPAND,
        messages,
        temperature=temperature,
    )
    expanded = _normalize_expanded_artist_prompt(raw)
    return expanded


def _iter_ollama_chat_deltas(
    model: str,
    messages: list[dict],
    *,
    temperature: float,
):
    """Stream assistant token deltas from Ollama ``/api/chat`` (``stream: true``)."""
    url = f"{OLLAMA_BASE}/api/chat"
    payload: dict = {
        "model": model,
        "messages": messages,
        "stream": True,
        "options": _ollama_chat_options(temperature=temperature),
    }
    try:
        with httpx.Client(timeout=None) as client:
            with client.stream("POST", url, json=payload) as r:
                if r.status_code != 200:
                    body = r.read().decode(errors="replace")
                    raise HTTPException(
                        status_code=502,
                        detail=f"Ollama error {r.status_code}: {body[:2000]}",
                    )
                for line in r.iter_lines():
                    if not line:
                        continue
                    try:
                        data = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if data.get("done") is True:
                        break
                    msg = data.get("message")
                    if isinstance(msg, dict):
                        piece = msg.get("content")
                        if isinstance(piece, str) and piece:
                            yield piece
    except HTTPException:
        raise
    except httpx.RequestError as e:
        raise HTTPException(
            status_code=502,
            detail=f"Could not reach Ollama at {OLLAMA_BASE}: {e}",
        ) from e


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
    if key == ThinkingMode.FLASH.value:
        return ThinkingMode.FLASH.value
    if key == ThinkingMode.ULTIMATE.value:
        return ThinkingMode.ULTIMATE.value
    if key == ThinkingMode.ARTIST.value:
        return ThinkingMode.ARTIST.value
    return ThinkingMode.BRAIN.value


def _model_for_thinking_mode(mode_key: str) -> str:
    if mode_key == ThinkingMode.FLASH.value:
        return OLLAMA_MODEL_FLASH
    if mode_key == ThinkingMode.ULTIMATE.value:
        return OLLAMA_MODEL_ULTIMATE
    if mode_key == ThinkingMode.ARTIST.value:
        return OLLAMA_MODEL_BRAIN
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


@dataclass(frozen=True)
class _PreparedChat:
    """Shared setup for ``/chat`` and ``/chat/stream`` (Ollama or local image branch)."""

    session: ChatSession
    stored_user_content: str
    attachment_stored: str | None
    model: str
    mode_key: str
    prior: list
    image_b64: str | None
    branch_local_image: bool
    local_image_outcome: LocalImageResult | None
    local_gen_seconds: float | None
    ollama_messages: list[dict] | None
    sys_settings: SystemSettings | None
    #: When ``mode`` is Artist and SDXL fails, surface this text instead of raising.
    artist_fallback_message: str | None = None


def _save_chat_turn_messages(
    db: OrmSession,
    *,
    session_id: int,
    stored_user_content: str,
    attachment_stored: str | None,
    text: str,
    mode_key: str,
    generation_duration: float,
    label: str,
) -> None:
    user_msg = Message(
        session_id=session_id,
        role=ROLE_USER,
        content=stored_user_content,
        attachment_path=attachment_stored,
    )
    assistant_msg = Message(
        session_id=session_id,
        role=ROLE_ASSISTANT,
        content=text,
        used_mode=mode_key,
        generation_duration=generation_duration,
    )
    db.add(user_msg)
    db.add(assistant_msg)
    _commit_or_http_500(db, label)
    logger.info("Saved user+assistant messages for session_id=%s", session_id)


def _prepare_chat(
    request: Request,
    body: ChatRequest,
    db: OrmSession,
) -> _PreparedChat:
    attachment_stored = _safe_upload_basename(body.attachment_filename)
    if not body.prompt.strip() and not attachment_stored:
        raise HTTPException(
            status_code=400,
            detail="Either prompt or attachment_filename is required",
        )

    logger.info(
        "Incoming request: chat prepare (session_id=%r, prompt_len=%d, attachment=%r, mode=%r)",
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
            model = _vision_model_for_image(body.model)
            logger.info("/chat vision turn model=%s attachment=%s", model, attachment_stored)
        elif kind == "text_context":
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

    # Artist mode: Ollama expands the user request, then SDXL generates from that text.
    # Runs before keyword-based image routing so explicit mode wins over prompt text.
    if image_b64 is None and mode_key == ThinkingMode.ARTIST.value:
        raw_artist_request = (body.prompt or "").strip() or (
            stored_user_content or ""
        ).strip()
        sys_settings = _get_system_settings_singleton(db)
        gen_t0 = time.perf_counter()
        img_prompt = raw_artist_request
        try:
            expanded = _expand_artist_prompt_via_ollama(
                raw_artist_request,
                temperature=float(sys_settings.temperature),
            )
            if expanded:
                img_prompt = expanded
                logger.info(
                    "Artist prompt expansion: model=%s chars_in=%d chars_out=%d preview=%r",
                    OLLAMA_MODEL_ARTIST_EXPAND,
                    len(raw_artist_request),
                    len(expanded),
                    expanded[:160] + ("…" if len(expanded) > 160 else ""),
                )
            else:
                logger.warning(
                    "Artist prompt expansion empty; using raw user prompt (len=%d)",
                    len(raw_artist_request),
                )
        except HTTPException as exp_exc:
            d = exp_exc.detail
            detail = d if isinstance(d, str) else str(d)
            logger.warning(
                "Artist prompt expansion failed (%s); using raw prompt for SDXL",
                detail,
            )
        try:
            outcome = generate_image_task(
                img_prompt,
                public_origin=str(request.base_url).rstrip("/"),
                for_artist_mode=True,
            )
        except HTTPException as e:
            d = e.detail
            detail = d if isinstance(d, str) else str(d)
            friendly = (
                "I couldn't generate an image right now. "
                f"{detail}"
            )
            logger.warning("Artist mode SDXL: %s", detail)
            return _PreparedChat(
                session=session,
                stored_user_content=stored_user_content,
                attachment_stored=attachment_stored,
                model="sdxl-turbo",
                mode_key=mode_key,
                prior=prior,
                image_b64=image_b64,
                branch_local_image=False,
                local_image_outcome=None,
                local_gen_seconds=None,
                ollama_messages=None,
                sys_settings=None,
                artist_fallback_message=friendly,
            )
        except Exception:
            logger.exception("Artist mode: SDXL generation failed")
            friendly = (
                "I couldn't generate an image — the image worker encountered an error. "
                "Try again shortly, or check that GPU drivers and diffusers/torch are installed."
            )
            return _PreparedChat(
                session=session,
                stored_user_content=stored_user_content,
                attachment_stored=attachment_stored,
                model="sdxl-turbo",
                mode_key=mode_key,
                prior=prior,
                image_b64=image_b64,
                branch_local_image=False,
                local_image_outcome=None,
                local_gen_seconds=None,
                ollama_messages=None,
                sys_settings=None,
                artist_fallback_message=friendly,
            )
        generation_duration = round(time.perf_counter() - gen_t0, 6)
        return _PreparedChat(
            session=session,
            stored_user_content=stored_user_content,
            attachment_stored=attachment_stored,
            model=CHAT_IMAGE_MODEL_SDXL_TURBO,
            mode_key=mode_key,
            prior=prior,
            image_b64=image_b64,
            branch_local_image=True,
            local_image_outcome=outcome,
            local_gen_seconds=generation_duration,
            ollama_messages=None,
            sys_settings=None,
        )

    # Image routing uses the user's ``prompt`` field only (see module note above).
    _router_prompt = (body.prompt or "").strip()
    _wants_image = image_b64 is None and _prompt_requests_local_image(_router_prompt)
    if image_b64 is None:
        logger.info(
            "/chat image-router: wants_image=%s prompt_len=%d preview=%r",
            _wants_image,
            len(_router_prompt),
            _router_prompt[:120] + ("…" if len(_router_prompt) > 120 else ""),
        )
    if _wants_image:
        logger.info("Prompt router: SDXL local image generation session_id=%s", session.id)
        sys_settings = _get_system_settings_singleton(db)
        img_prompt = _router_prompt
        try:
            expanded = _expand_artist_prompt_via_ollama(
                _router_prompt,
                temperature=float(sys_settings.temperature),
            )
            if expanded:
                img_prompt = expanded
                logger.info(
                    "Image-router prompt expansion: model=%s chars_in=%d chars_out=%d preview=%r",
                    OLLAMA_MODEL_ARTIST_EXPAND,
                    len(_router_prompt),
                    len(expanded),
                    expanded[:160] + ("…" if len(expanded) > 160 else ""),
                )
            else:
                logger.warning(
                    "Image-router prompt expansion empty; using raw prompt (len=%d)",
                    len(_router_prompt),
                )
        except HTTPException as exp_exc:
            d = exp_exc.detail
            detail = d if isinstance(d, str) else str(d)
            logger.warning(
                "Image-router prompt expansion failed (%s); using raw prompt for SDXL",
                detail,
            )
        gen_t0 = time.perf_counter()
        outcome = generate_image_task(
            img_prompt,
            public_origin=str(request.base_url).rstrip("/"),
        )
        generation_duration = round(time.perf_counter() - gen_t0, 6)
        return _PreparedChat(
            session=session,
            stored_user_content=stored_user_content,
            attachment_stored=attachment_stored,
            model="local-image-gen",
            mode_key=mode_key,
            prior=prior,
            image_b64=image_b64,
            branch_local_image=True,
            local_image_outcome=outcome,
            local_gen_seconds=generation_duration,
            ollama_messages=None,
            sys_settings=None,
            artist_fallback_message=None,
        )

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

    if mode_key == ThinkingMode.FLASH.value:
        system_injection = f"{system_injection}\n\n{MODE_FLASH_INSTRUCTION}"
    elif mode_key == ThinkingMode.BRAIN.value:
        system_injection = f"{system_injection}\n\n{MODE_BRAIN_INSTRUCTION}"
    elif mode_key == ThinkingMode.ULTIMATE.value:
        system_injection = f"{system_injection}\n\n{MODE_ULTIMATE_INSTRUCTION}"
    elif mode_key == ThinkingMode.ARTIST.value:
        system_injection = f"{system_injection}\n\n{MODE_ARTIST_INSTRUCTION}"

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
    return _PreparedChat(
        session=session,
        stored_user_content=stored_user_content,
        attachment_stored=attachment_stored,
        model=model,
        mode_key=mode_key,
        prior=prior,
        image_b64=image_b64,
        branch_local_image=False,
        local_image_outcome=None,
        local_gen_seconds=None,
        ollama_messages=ollama_messages,
        sys_settings=sys_settings,
        artist_fallback_message=None,
    )


@app.post("/chat", response_model=ChatResponse)
def chat(
    request: Request,
    body: ChatRequest,
    background_tasks: BackgroundTasks,
    db: OrmSession = Depends(get_db),
) -> ChatResponse:
    """Non-streaming chat. Image prompts (``draw`` / ``generate image`` in the text) are handled in
    [_prepare_chat] before any Ollama call; see [generate_image_task] and [get_image_pipe]."""
    p = _prepare_chat(request, body, db)

    # Explicit Artist mode: SDXL path or graceful text on failure (no Ollama).
    if body.mode == "Artist" and p.artist_fallback_message is not None:
        _save_chat_turn_messages(
            db,
            session_id=p.session.id,
            stored_user_content=p.stored_user_content,
            attachment_stored=p.attachment_stored,
            text=p.artist_fallback_message,
            mode_key=p.mode_key,
            generation_duration=0.0,
            label="chat save user+assistant (Artist SDXL fallback)",
        )
        if len(p.prior) == 0:
            background_tasks.add_task(
                _bg_auto_name_session, p.session.id, p.stored_user_content
            )
        return ChatResponse(
            type="text",
            url=None,
            response=p.artist_fallback_message,
            model=p.model,
            session_id=p.session.id,
            used_mode=p.mode_key,
            generation_duration=0.0,
        )

    if p.branch_local_image:
        assert p.local_image_outcome is not None and p.local_gen_seconds is not None
        text = p.local_image_outcome.assistant_markdown
        _save_chat_turn_messages(
            db,
            session_id=p.session.id,
            stored_user_content=p.stored_user_content,
            attachment_stored=p.attachment_stored,
            text=text,
            mode_key=p.mode_key,
            generation_duration=p.local_gen_seconds,
            label="chat save user+assistant messages (local image)",
        )
        if len(p.prior) == 0:
            background_tasks.add_task(
                _bg_auto_name_session, p.session.id, p.stored_user_content
            )
        up = p.local_image_outcome.url_path
        return ChatResponse(
            type="image",
            url=up,
            response=text,
            model=p.model,
            session_id=p.session.id,
            used_mode=p.mode_key,
            generation_duration=p.local_gen_seconds,
            image=ChatImagePayload(url=up),
        )

    assert p.ollama_messages is not None and p.sys_settings is not None
    gen_t0 = time.perf_counter()
    text = _post_ollama_chat(
        p.model,
        p.ollama_messages,
        temperature=p.sys_settings.temperature,
    )
    generation_duration = round(time.perf_counter() - gen_t0, 6)
    if p.mode_key == "ultimate":
        logger.info("/chat mode=ultimate: single Ollama call done (len=%d)", len(text))

    if p.image_b64 is not None:
        rest = text.lstrip()
        if not rest.startswith(VISION_IMAGE_REPLY_PREAMBLE):
            text = f"{VISION_IMAGE_REPLY_PREAMBLE}\n\n{rest}"

    _save_chat_turn_messages(
        db,
        session_id=p.session.id,
        stored_user_content=p.stored_user_content,
        attachment_stored=p.attachment_stored,
        text=text,
        mode_key=p.mode_key,
        generation_duration=generation_duration,
        label="chat save user+assistant messages",
    )

    if len(p.prior) == 0:
        background_tasks.add_task(
            _bg_auto_name_session, p.session.id, p.stored_user_content
        )

    return ChatResponse(
        type="text",
        url=None,
        response=text,
        model=p.model,
        session_id=p.session.id,
        used_mode=p.mode_key,
        generation_duration=generation_duration,
    )


@app.post("/chat/stream")
def chat_stream(
    request: Request,
    body: ChatRequest,
    background_tasks: BackgroundTasks,
    db: OrmSession = Depends(get_db),
) -> StreamingResponse:
    """SSE stream: ``data: {"delta": "..."}`` tokens, then ``data: {"done": true, ...}`` matching [ChatResponse].

    Keeps the HTTP connection busy so proxies and middleboxes are less likely to idle-drop long runs.
    """
    p = _prepare_chat(request, body, db)

    if body.mode == "Artist" and p.artist_fallback_message is not None:
        _save_chat_turn_messages(
            db,
            session_id=p.session.id,
            stored_user_content=p.stored_user_content,
            attachment_stored=p.attachment_stored,
            text=p.artist_fallback_message,
            mode_key=p.mode_key,
            generation_duration=0.0,
            label="chat stream save (Artist SDXL fallback)",
        )
        if len(p.prior) == 0:
            background_tasks.add_task(
                _bg_auto_name_session, p.session.id, p.stored_user_content
            )
        payload = ChatResponse(
            type="text",
            url=None,
            response=p.artist_fallback_message,
            model=p.model,
            session_id=p.session.id,
            used_mode=p.mode_key,
            generation_duration=0.0,
        ).model_dump(mode="json")

        def artist_fallback_once():
            yield f"data: {json.dumps({'done': True, **payload})}\n\n".encode(
                "utf-8",
            )

        return StreamingResponse(
            artist_fallback_once(),
            media_type="text/event-stream",
        )

    if p.branch_local_image:
        assert p.local_image_outcome is not None and p.local_gen_seconds is not None
        text = p.local_image_outcome.assistant_markdown
        _save_chat_turn_messages(
            db,
            session_id=p.session.id,
            stored_user_content=p.stored_user_content,
            attachment_stored=p.attachment_stored,
            text=text,
            mode_key=p.mode_key,
            generation_duration=p.local_gen_seconds,
            label="chat save (local image stream)",
        )
        if len(p.prior) == 0:
            background_tasks.add_task(
                _bg_auto_name_session, p.session.id, p.stored_user_content
            )
        _up = p.local_image_outcome.url_path
        payload = ChatResponse(
            type="image",
            url=_up,
            response=text,
            model=p.model,
            session_id=p.session.id,
            used_mode=p.mode_key,
            generation_duration=p.local_gen_seconds,
            image=ChatImagePayload(url=_up),
        ).model_dump(mode="json")

        def local_once():
            yield f"data: {json.dumps({'done': True, **payload})}\n\n".encode(
                "utf-8"
            )

        return StreamingResponse(local_once(), media_type="text/event-stream")

    assert p.ollama_messages is not None and p.sys_settings is not None
    sid = p.session.id
    stored = p.stored_user_content
    att = p.attachment_stored
    prior_n = len(p.prior)
    mode_key = p.mode_key
    ollama_model = p.model
    msgs = p.ollama_messages
    temp = p.sys_settings.temperature
    image_b64 = p.image_b64

    def event_gen():
        pieces: list[str] = []
        gen_t0 = time.perf_counter()
        try:
            for delta in _iter_ollama_chat_deltas(
                ollama_model,
                msgs,
                temperature=temp,
            ):
                pieces.append(delta)
                yield f"data: {json.dumps({'delta': delta})}\n\n".encode("utf-8")
        except HTTPException as e:
            err_detail = e.detail if isinstance(e.detail, str) else str(e.detail)
            yield f"data: {json.dumps({'done': True, 'error': err_detail})}\n\n".encode(
                "utf-8"
            )
            return

        text = "".join(pieces)
        generation_duration = round(time.perf_counter() - gen_t0, 6)
        if mode_key == "ultimate":
            logger.info(
                "/chat/stream mode=ultimate: stream done (len=%d)", len(text)
            )
        if image_b64 is not None:
            rest = text.lstrip()
            if not rest.startswith(VISION_IMAGE_REPLY_PREAMBLE):
                text = f"{VISION_IMAGE_REPLY_PREAMBLE}\n\n{rest}"

        dbw = SessionLocal()
        try:
            _save_chat_turn_messages(
                dbw,
                session_id=sid,
                stored_user_content=stored,
                attachment_stored=att,
                text=text,
                mode_key=mode_key,
                generation_duration=generation_duration,
                label="chat save user+assistant messages (stream)",
            )
        finally:
            dbw.close()

        if prior_n == 0:
            background_tasks.add_task(_bg_auto_name_session, sid, stored)

        final = ChatResponse(
            type="text",
            url=None,
            response=text,
            model=ollama_model,
            session_id=sid,
            used_mode=mode_key,
            generation_duration=generation_duration,
        ).model_dump(mode="json")
        yield f"data: {json.dumps({'done': True, **final})}\n\n".encode("utf-8")

    return StreamingResponse(event_gen(), media_type="text/event-stream")


if not STATIC_DIR.is_dir():
    os.makedirs(STATIC_DIR, exist_ok=True)
if not STATIC_IMAGES_DIR.is_dir():
    os.makedirs(STATIC_IMAGES_DIR, exist_ok=True)
app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(
        app,
        host="0.0.0.0",
        port=8000,
        timeout_keep_alive=600,
    )
