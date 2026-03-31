# AI Assistant

## Project overview

**AI Assistant** is a **desktop-first local AI companion** built with **Flutter** (client) and **FastAPI** (control plane). It keeps your data on-device by default: conversations live in **SQLite**, inference runs through **Ollama**, and optional **RAG** adds file-grounded memory.

| Capability | Implementation |
|------------|----------------|
| **Text chat** | REST `POST /chat`, markdown rendering, session + folder organization |
| **Voice** | **Input:** `speech_to_text` (platform STT, including Windows). **Output:** `flutter_tts` |
| **Images** | Uploads + **vision** models via Ollama (`images` in chat API) |
| **Thinking modes** | **Flash**, **Brain**, and **Ultimate** — different Ollama models and system instructions |
| **Persona** | `SystemSettings` + editable system prompt (Settings screen) |

**Stack:** Flutter (Windows primary target; Android/iOS/desktop-capable), FastAPI, Ollama, SQLite, optional ChromaDB for embeddings.

---

## Table of contents

1. [Quick start](#quick-start)  
2. [How it works](#how-it-works)  
3. [Hardware optimization — 16 GB RAM](#hardware-optimization--16-gb-ram)  
4. [Troubleshooting & bug log](#troubleshooting--bug-log)  
5. [Roadmap](#roadmap)  
6. [Configuration reference](#configuration-reference)

---

## Quick start

Run steps in order: **Ollama** (models), then **backend**, then **frontend**. Adjust paths if your clone lives elsewhere.

### Backend setup (PowerShell)

From the **repository root** (one block):

```powershell
cd server; python -m venv venv; .\venv\Scripts\activate; pip install -r requirements.txt; python main.py
```

The API listens on **port 8000** by default (`python main.py` → Uvicorn). Use **Ctrl+C** to stop.

**macOS / Linux** (equivalent):

```bash
cd server
python -m venv venv && source venv/bin/activate && pip install -r requirements.txt && python main.py
```

### Ollama setup

Ensure the Ollama runtime is available. On many installs the engine already runs in the background; if not, start it, then pull models:

```bash
ollama serve; ollama pull llama3.2; ollama pull deepseek-r1:8b
```

If your Ollama app is **already running** in the tray/background, skip `ollama serve` and run only the two `pull` lines (e.g. in another terminal).

**Optional (image understanding):**

```bash
ollama pull llava
```

Confirm:

```bash
curl http://localhost:11434/api/tags
```

### Frontend setup

From the **repository root**:

```bash
flutter pub get; flutter run -d windows
```

For other devices, replace `-d windows` (e.g. `-d android`). If the app cannot reach the API, set `kApiBase` in `lib/api_config.dart` (e.g. Android emulator: `http://10.0.2.2:8000`).

---

## How it works

### Persona engine (`SystemSettings` + system prompt)

The server builds **two system messages** for every Ollama call:

1. **Master persona** — From the **`system_settings`** row (singleton, id `1`). It is assembled in code as a fixed template: assistant **name**, **role**, **domain**, **character/tone**, plus optional **strict mode** (“only use provided context”) and, when **expertise level** is high, an instruction to use advanced terminology and skip basic explanations.

2. **Injection layer** — From the **`settings` key/value** store (`system_prompt` key): your long-form instructions. This block is then **merged** with:
   - **RAG snippets** (if Chroma retrieval returns hits),
   - **Mode-specific** instructions (Flash / Brain / Ultimate).

So: **SQLite persona** = who the assistant is; **KV system prompt + RAG + mode** = how it should behave for this turn. Temperature and **`num_ctx`** are passed in Ollama `options` from saved settings and server constants.

### Thinking modes

The Flutter **Thinking Mode** control sets `selectedMode` (`flash` | `brain` | `ultimate`) on `POST /chat`. The backend maps that to an Ollama **text** model and appends a short mode line to the second system message.

| Mode | Typical model (env defaults) | System flavor |
|------|-------------------------------|---------------|
| **Flash** | `llama3.2` (`OLLAMA_MODEL_FLASH`) | Extremely brief replies |
| **Brain** | `llama3.2` (`OLLAMA_MODEL_BRAIN`) | Balanced, precise default |
| **Ultimate** | `deepseek-r1:8b` (`OLLAMA_MODEL_ULTIMATE`) | Longer, “reasoning-oriented” instruction |

**Context window:** `OLLAMA_NUM_CTX` is **8192** in `server/main.py` for **all** text generations (Flash, Brain, Ultimate). Ultimate does not use a separate context constant — it shares the same `num_ctx` budget; the main difference is the **weights** (DeepSeek R1) and the **Ultimate** system line.

**Vision turns:** If the user attaches an **image**, the server routes to a **vision-capable** model (`OLLAMA_VISION_MODEL`, default `llava`) instead of the mode’s text-only model.

### State management — `activeFolderId` and new chats

New conversations are created when the client calls **`POST /chat` without `session_id`**. The payload can include **`folder_id`**.

In `chat_screen.dart`:

- **`_selectedFolderId`** holds the folder the user chose in the sidebar as the **target for the next new chat**.
- It is passed to the sidebar as **`activeFolderId`**, and **`onActiveFolderChanged`** updates `_selectedFolderId` when the user selects a folder (or clears it for “unfiled”).
- On send, if there is no `_currentSessionId`, the client sets `folder_id` in the JSON body to **`_selectedFolderId`**, so the created `ChatSession` row is filed correctly.
- After the first reply, the server returns **`session_id`**; subsequent messages reuse that id and no longer rely on `folder_id` for routing.

If the folder tree reloads and the selected folder disappears, **`_selectedFolderId`** is cleared to avoid invalid ids.

---

## Hardware optimization — 16 GB RAM

### Model swapping (Llama vs DeepSeek)

Ollama **loads weights per model**. **Flash** and **Brain** default to **Llama 3.2**; **Ultimate** switches to **DeepSeek R1 (8B)**. Moving between modes can **unload** one model’s weights from VRAM/RAM to **load** another. On ~**16 GB** systems:

- Expect **latency** on the first Ultimate message after a long Llama-only session (cold load).
- Avoid running heavy browsers, other LLM tools, or large embedding jobs at the same time as **Ultimate**.
- You can point **Ultimate** at a smaller model via `OLLAMA_MODEL_ULTIMATE` if R1 is too heavy.

### `num_ctx` — RAM vs “memory”

**`num_ctx` (8192)** is the **maximum context length in tokens** for one generation: system messages, recent history, and the current user turn share this **single budget**.

| Effect of higher `num_ctx` | Tradeoff |
|----------------------------|----------|
| More **conversation + file text** fits in-context | **Larger KV cache** → more **RAM/VRAM** per request |
| Better coherence on long threads | Slower prefill; higher risk of **OOM** on 16 GB machines |

**“Memory” in the UX sense** (past chats, folders) is **SQLite**, not `num_ctx`. **RAG** adds retrieved chunks into the prompt, which **consumes** part of the same `num_ctx` budget. If you hit swapping or crashes, **lower** `OLLAMA_NUM_CTX` (e.g. 4096) in `server/main.py` before lowering model size.

---

## Troubleshooting & bug log

### Windows STT plugin — main-thread / dispatcher behavior

**Issue:** On Windows, **`speech_to_text_windows`** can invoke callbacks **off the Flutter UI isolate**. **`setState`**, `TextEditingController` updates, or assumptions about **`SpeechRecognitionResult.alternates`** from a static context may throw or silently fail.

**Mitigations in this repo:**

- **`_safeRecognizedText`** — Defensively reads `alternates` and falls back so empty or broken alternates do not crash parsing.
- **Callbacks** — `onStatus` / `onError` check **`mounted`** before `setState`.
- **Final vs partial results** — Final transcripts trigger send only once (`_speechHandledFinalSend`) to avoid duplicate sends when the user releases the mic.

**If you still see threading errors:** Ensure any **custom** STT code wraps UI work in a **main-frame callback**, e.g. `WidgetsBinding.instance.addPostFrameCallback((_) { ... })`, or schedule with `scheduleMicrotask` + mounted checks so **`setState`** never runs from a raw platform callback thread.

### HTTP timeout — long reasoning (Ultimate)

**Issue:** **Ultimate / DeepSeek** can take tens of seconds to minutes; default short HTTP clients time out.

**Fixes:**

- **Flutter → FastAPI:** `_postChatRound` uses **`Duration(minutes: 5)`** on the chat `http.post`.
- **FastAPI → Ollama:** **`httpx.Client(timeout=None)`** so the server does not abort slow Ollama responses. (You may cap this in code with e.g. `httpx.Timeout(300.0)` if you need an upper bound.)

If errors persist, increase the Flutter timeout or check **proxies / firewalls** for idle timeouts.

---

## Roadmap

| Phase | Focus |
|-------|--------|
| **Next** | **Local vector DB (RAG) for file memory** — Expand reliable chunking, retrieval quality, and optional metadata (folder/session scoping); Chroma + embeddings are already wired for many text/PDF types. |
| **Next** | **Multi-model image vision** — Smarter routing (user or per-attachment model choice), broader vision model support, and tighter UX around **`OLLAMA_VISION_MODEL`** vs mode presets. |

---

## Configuration reference

| Variable | Default | Role |
|----------|---------|------|
| `OLLAMA_HOST` | `http://localhost:11434` | Ollama base URL |
| `OLLAMA_MODEL_FLASH` / `BRAIN` / `ULTIMATE` | `llama3.2` / `llama3.2` / `deepseek-r1:8b` | Per-mode text models |
| `OLLAMA_VISION_MODEL` | `llava` | Image attachments |
| `OLLAMA_NUM_CTX` | `8192` (constant in code) | Context window |
| `CHROMA_DATA_DIR`, `RAG_TOP_K`, … | see `server/rag_memory.py` | RAG |

API base for the app: **`lib/api_config.dart`** → `kApiBase`.

---

*Local-first by design: you control Ollama, the database, and optional vector data on your machine.*
