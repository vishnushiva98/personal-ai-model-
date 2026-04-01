# AI Assistant

## Project overview

**AI Assistant** is a **desktop-first local AI companion** built with **Flutter** (client) and **FastAPI** (control plane). It keeps your data on-device by default: conversations live in **SQLite**, inference runs through **Ollama**, and optional **RAG** adds file-grounded memory.

| Capability | Implementation |
|------------|----------------|
| **Text chat** | REST `POST /chat`, GitHub-flavored **markdown** (syntax highlighting, **Copy** on fenced code), sessions + folders |
| **Voice** | **Input:** `speech_to_text` (platform STT, including Windows). **Output:** `flutter_tts` |
| **Images** | Uploads + **vision** model (`OLLAMA_VISION_MODEL`, default **llava**); **Artist** mode uses local **SDXL-Turbo** (diffusers) for text-to-image; draw-style prompts can also trigger local generation |
| **Thinking modes** | **Flash**, **Brain**, **Ultimate**, **Artist** — text modes map to Ollama + instructions; **Artist** bypasses Ollama for image turns; switching runs **`POST /warmup`** (text models) and briefly locks send |
| **Persona** | SQLite source of truth: **`GET /settings`**, **`PUT /settings`**, **`GET /settings/options`**, persisted **`last_used_mode`** |
| **Session titles** | First turn in a chat: background **`/api/generate`** (**`OLLAMA_MODEL_SESSION_TITLE`**, default `llama3.2`) → **three-word** title |
| **Chat polish** | Ultimate typing row: live **timer**; **Show Reasoning** for extracted CoT; **smart auto-scroll**; assistant footer can show **mode + generation time** |
| **App bar** | **AI name** from settings (default label **Lumina AI** if empty); green dot when the backend settings endpoint responds |

**Stack:** Flutter (Windows primary target; Android/iOS/desktop-capable), FastAPI, Ollama, SQLite, optional ChromaDB for embeddings. Notable Dart packages: **`provider`**, **`flutter_markdown`**, **`flutter_highlight`**, **`markdown`**, **`desktop_drop`** (drag-and-drop on supported desktops).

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

`server/requirements.txt` already pins **`torch`**, **`diffusers`**, **`transformers`**, **`accelerate`**, and related deps for **Artist / SDXL** and other features. If you prefer to install or refresh those explicitly in an activated venv, run in a terminal:

```bash
pip install diffusers transformers accelerate torch
```

(On Windows PowerShell, same command after `.\venv\Scripts\activate`. For a CUDA GPU, install the **appropriate `torch` build** for your platform from [PyTorch](https://pytorch.org/get-started/locally/) first if the default wheel is CPU-only.)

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

The Flutter **Thinking Mode** control sets **`ChatMode`** (`flash` | `brain` | `ultimate` | `artist`); `POST /chat` sends a title-case **`mode`** (e.g. **`Artist`**). The backend maps text modes to an Ollama **text** model and appends a short mode line to the second system message. **Artist** (no vision attachment) runs **SDXL-Turbo** locally and returns **`type: "image"`** with no Ollama call for that turn.

| Mode | Typical model (env defaults) | System flavor |
|------|-------------------------------|---------------|
| **Flash** | `llama3.2` (`OLLAMA_MODEL_FLASH`) | Extremely brief replies |
| **Brain** | `llama3.2` (`OLLAMA_MODEL_BRAIN`) | Balanced, precise default |
| **Ultimate** | `deepseek-r1:8b` (`OLLAMA_MODEL_ULTIMATE`) | Longer, “reasoning-oriented” instruction |
| **Artist** | **Stable Diffusion XL Turbo** (`stabilityai/sdxl-turbo` via diffusers; response `model` **`Stable-Diffusion-Turbo`**) | Text-to-image (2 steps @ 512×512); structured markdown includes a **code block** with the prompt |

The **`POST /chat`** JSON response includes **`used_mode`** and server-measured **`generation_duration`** (seconds); the Flutter client can show a compact **mode · time** line on assistant bubbles.

**Context window:** `OLLAMA_NUM_CTX` is **8192** in `server/main.py` for **all** text generations (Flash, Brain, Ultimate). **Artist** image turns do not use Ollama context. Ultimate does not use a separate context constant — it shares the same `num_ctx` budget; the main difference is the **weights** (DeepSeek R1) and the **Ultimate** system line.

**Vision turns:** If the user attaches an **image** (drop, picker, or drag‑and‑drop on desktop), the server routes that turn to a **vision-capable** model (`_vision_model_for_image` → **`OLLAMA_VISION_MODEL`**, default `llava`) instead of the Flash/Brain/Ultimate **text** model. The saved assistant message begins with a fixed preamble (*“I see you’ve shared an image. Switching to Vision mode to analyze…”*) followed by the model’s answer.

### Session auto-title (first message)

On the **first** message of a session (`GET` history empty prior to the turn), the API still returns the chat response immediately; in the **background** it calls Ollama **`/api/generate`** with **`OLLAMA_MODEL_SESSION_TITLE`** (default `llama3.2`) to produce a **three-word** title and updates the `sessions.title` row. Refresh the sidebar (or rely on the client’s `fetchFolders` after send) to see it.

### Reasoning & code in the Flutter client

Assistant markdown uses **`flutter_markdown`** plus **`flutter_highlight`** (VS Code–style **vs2015** theme) for fenced code blocks. **`CopyableCodeBlockBuilder`** adds a **Copy** control on each block. Chain-of-thought segments (several regex patterns, including common DeepSeek / fenced *reasoning* blocks—see **`lib/assistant_markdown.dart`**) are stripped from the main body and shown in a collapsible **Show Reasoning** row (light-bulb label).

While a reply is in flight, the chat list **keeps scrolling to the bottom** unless the user has **scrolled up** beyond a small threshold (then auto-follow pauses until they return near the bottom or send again).

### Settings sync & mode warmup

On startup the client **`GET /settings`** and applies **`last_used_mode`** and **AI name** (and marks the backend “online” after a successful fetch). Changing thinking mode runs **`PATCH /settings/last-used-mode`**, **`POST /warmup`** for the target model, and a short **“Preparing AI…”** UX hold on send.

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
| **Next** | **Vision UX** — Optional per-session or per-drop model override on top of **`OLLAMA_VISION_MODEL`** / vision preamble behavior. |

---

## Configuration reference

| Variable | Default | Role |
|----------|---------|------|
| `OLLAMA_HOST` | `http://localhost:11434` | Ollama base URL |
| `OLLAMA_MODEL_FLASH` / `BRAIN` / `ULTIMATE` | `llama3.2` / `llama3.2` / `deepseek-r1:8b` | Per-mode text models |
| `OLLAMA_MODEL_SESSION_TITLE` | `llama3.2` | Background **three-word** chat title on first turn (`/api/generate`) |
| `OLLAMA_VISION_MODEL` | `llava` | Image attachments (vision Ollama model name) |
| `OLLAMA_NUM_CTX` | `8192` (constant in code) | Context window |
| `SDXL_DEVICE` | *(auto)* `cuda` if available else `cpu` | Force `cpu` or `cuda` for local SDXL |
| `OLLAMA_UNLOAD_BEFORE_SDXL` | `1` (true) | Unload Ollama models before SDXL to reduce VRAM spikes (~16 GB GPUs) |
| `PUBLIC_BASE_URL` | *(empty)* | Optional absolute base for image URLs in markdown |
| `CHROMA_DATA_DIR`, `RAG_TOP_K`, … | see `server/rag_memory.py` | RAG |

API base for the app: **`lib/api_config.dart`** → `kApiBase`.

---

*Local-first by design: you control Ollama, the database, and optional vector data on your machine.*
