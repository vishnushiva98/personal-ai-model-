"""Long-term memory: ChromaDB + sentence-transformers for RAG."""

from __future__ import annotations

import logging
import os
import re
import threading
from pathlib import Path

logger = logging.getLogger("ai_assistant.rag")

CHROMA_PATH = Path(
    os.environ.get("CHROMA_DATA_DIR", "chroma_data"),
).resolve()
RAG_COLLECTION_NAME = "memory"
RAG_TOP_K = int(os.environ.get("RAG_TOP_K", "3"))
CHROMA_EMBEDDING_MODEL = os.environ.get(
    "CHROMA_EMBEDDING_MODEL",
    "all-MiniLM-L6-v2",
)
MAX_RAG_INDEX_BYTES = int(os.environ.get("MAX_RAG_INDEX_BYTES", str(8 * 1024 * 1024)))
MAX_CHUNK_CHARS = int(os.environ.get("RAG_MAX_CHUNK_CHARS", "2000"))

_TEXT_CONTEXT_EXT = frozenset({".txt", ".py", ".csv"})
_RAG_EXTRA_TEXT_EXT = frozenset(
    {
        ".md",
        ".json",
        ".jsonl",
        ".js",
        ".ts",
        ".tsx",
        ".jsx",
        ".mjs",
        ".cjs",
        ".html",
        ".htm",
        ".css",
        ".xml",
        ".yaml",
        ".yml",
        ".toml",
        ".sql",
        ".sh",
        ".bash",
        ".zsh",
        ".ps1",
        ".bat",
        ".cmd",
        ".dart",
        ".java",
        ".kt",
        ".kts",
        ".swift",
        ".go",
        ".rs",
        ".cpp",
        ".cc",
        ".cxx",
        ".h",
        ".hpp",
        ".cs",
        ".php",
        ".rb",
        ".scala",
        ".lua",
        ".r",
        ".tex",
        ".rst",
        ".vue",
        ".svelte",
    }
)
_PDF_EXT = frozenset({".pdf"})

_RAG_INDEX_EXT = _TEXT_CONTEXT_EXT | _RAG_EXTRA_TEXT_EXT | _PDF_EXT

_chroma_lock = threading.Lock()
_collection = None


def should_rag_index(filename: str) -> bool:
    return Path(filename).suffix.lower() in _RAG_INDEX_EXT


def _get_collection():
    global _collection
    with _chroma_lock:
        if _collection is not None:
            return _collection
        try:
            import chromadb
            from chromadb.utils import embedding_functions
        except ImportError:
            logger.warning("chromadb not available; RAG memory disabled")
            return None

        CHROMA_PATH.mkdir(parents=True, exist_ok=True)
        ef = embedding_functions.SentenceTransformerEmbeddingFunction(
            model_name=CHROMA_EMBEDDING_MODEL,
        )
        client = chromadb.PersistentClient(path=str(CHROMA_PATH))
        _collection = client.get_or_create_collection(
            name=RAG_COLLECTION_NAME,
            embedding_function=ef,
        )
        logger.info(
            "ChromaDB collection %r ready at %s (model=%s)",
            RAG_COLLECTION_NAME,
            CHROMA_PATH,
            CHROMA_EMBEDDING_MODEL,
        )
        return _collection


def paragraph_chunks(text: str, max_chunk_chars: int = MAX_CHUNK_CHARS) -> list[str]:
    text = (text or "").strip()
    if not text:
        return []
    parts = re.split(r"\n\s*\n+", text)
    chunks: list[str] = []
    for p in parts:
        p = p.strip()
        if not p:
            continue
        if len(p) <= max_chunk_chars:
            chunks.append(p)
        else:
            start = 0
            while start < len(p):
                piece = p[start : start + max_chunk_chars].strip()
                if piece:
                    chunks.append(piece)
                start += max_chunk_chars
    return [c for c in chunks if c]


def _read_plaintext_file(path: Path) -> str:
    raw = path.read_bytes()
    if len(raw) > MAX_RAG_INDEX_BYTES:
        raw = raw[:MAX_RAG_INDEX_BYTES]
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return raw.decode("utf-8", errors="replace")


def _read_pdf_text(path: Path) -> str:
    from pypdf import PdfReader

    reader = PdfReader(str(path))
    parts: list[str] = []
    for page in reader.pages:
        t = page.extract_text()
        if t:
            parts.append(t)
    return "\n\n".join(parts)


def extract_text_for_rag(path: Path, stored_name: str) -> str | None:
    suf = Path(stored_name).suffix.lower()
    if suf not in _RAG_INDEX_EXT:
        return None
    try:
        if suf in _PDF_EXT:
            return _read_pdf_text(path)
        return _read_plaintext_file(path)
    except Exception:
        logger.exception("Failed to extract text for RAG: %s", stored_name)
        return None


def index_file_to_memory(path: Path, stored_name: str) -> int:
    """Chunk file text and upsert into Chroma. Returns number of chunks indexed."""
    col = _get_collection()
    if col is None:
        return 0
    text = extract_text_for_rag(path, stored_name)
    if not text or not text.strip():
        return 0
    chunks = paragraph_chunks(text)
    if not chunks:
        return 0
    ids = [f"{stored_name}#{i}" for i in range(len(chunks))]
    metadatas = [
        {"source": stored_name, "chunk": str(i)} for i in range(len(chunks))
    ]
    col.upsert(
        ids=ids,
        documents=chunks,
        metadatas=metadatas,
    )
    logger.info(
        "RAG indexed %d chunks from %s",
        len(chunks),
        stored_name,
    )
    return len(chunks)


def safe_index_file(path: Path, stored_name: str) -> None:
    try:
        index_file_to_memory(path, stored_name)
    except Exception:
        logger.exception("RAG indexing failed for %s", stored_name)


def retrieve_context(query: str, k: int = RAG_TOP_K) -> str:
    q = (query or "").strip()
    if not q:
        return ""
    col = _get_collection()
    if col is None:
        return ""
    try:
        n = max(1, k)
        res = col.query(query_texts=[q], n_results=n)
        docs_nested = res.get("documents")
        if not docs_nested or not docs_nested[0]:
            return ""
        parts = [str(d).strip() for d in docs_nested[0] if d and str(d).strip()]
        if not parts:
            return ""
        return "\n\n---\n\n".join(parts)
    except Exception:
        logger.exception("RAG retrieval failed")
        return ""
