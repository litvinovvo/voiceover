"""Voiceover MCP server: Fish Audio TTS (local MLX or the Fish Audio cloud API) + Whisper STT, voice library, admin API for the app.

    python -m voiceover.server        # http://127.0.0.1:8787/mcp
"""

import asyncio
import functools
import logging
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
from collections import deque
from datetime import datetime
from pathlib import Path
from typing import Annotated

import uvicorn
from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from mcp.server.transport_security import TransportSecuritySettings
from pydantic import Field
from starlette.requests import Request
from starlette.responses import FileResponse, JSONResponse, Response

from . import cloud, models, voices
from .config import (
    CATALOG,
    HOME,
    HOST,
    LANGUAGE_NAMES,
    LAUNCHD_LABEL,
    LOG_FILE,
    MODELS,
    OUTPUT_DIR,
    PORT,
    STT_MODEL,
    BUILD,
    VERSION,
    is_cloud,
    ram_gb,
    recommended_model,
)
from .engine import Cancelled, activity, engine, history
from .textprep import clean_text as _clean_text, detect_language, guide, instructions

log = logging.getLogger("voiceover")

NATIVE_SUFFIXES = {".wav", ".mp3", ".flac"}
CONVERT_SUFFIXES = {".m4a", ".aac", ".caf", ".aif", ".aiff", ".mp4"}
OUTPUT_NAME_RE = re.compile(r"[0-9]{8}-[0-9]{6}-[A-Za-z0-9-]{1,40}\.wav")


def _profile() -> models.Profile:
    return models.profile(voices.load_settings()["model"])


mcp = MCPServer(
    name="voiceover",
    title="Voiceover (Fish Audio TTS + Whisper STT)",
    instructions=instructions(_profile()),
    version=VERSION,
)


def _refresh_instructions() -> None:
    mcp._lowlevel_server.instructions = instructions(_profile())

STARTED = time.time()


def _explain(e: Exception) -> str:
    if isinstance(e, ValueError):
        return str(e)
    log.error("tool failed", exc_info=e)
    if isinstance(e, ImportError):
        return "the Voiceover app was just updated and the server is restarting; retry in a few seconds"
    if type(e).__name__ == "PortAudioError":
        return f"audio output unavailable ({e}); retry with play=false to only save the file"
    if isinstance(e, MemoryError):
        return "not enough memory to run the speech model; close other apps or pick a smaller model in the Voiceover app"
    return f"{type(e).__name__}: {e} (details in the Voiceover app, Logs tab)"


def tracked(fn):
    @functools.wraps(fn)
    def wrapper(*args, **kwargs):
        t = time.perf_counter()
        try:
            out = fn(*args, **kwargs)
        except ToolError:
            raise
        except Exception as e:
            activity.add(fn.__name__, (time.perf_counter() - t) * 1000, False, f"{type(e).__name__}: {e}")
            raise ToolError(_explain(e)) from e
        detail = ""
        if isinstance(out, dict):
            if "duration_s" in out:
                detail = f"{out.get('duration_s')}s audio, {(out.get('voice') or {}).get('title') or 'no voice'}: {out.get('text', '')[:120]}"
            elif "text" in out:
                detail = str(out["text"])[:160]
        activity.add(fn.__name__, (time.perf_counter() - t) * 1000, True, detail)
        return out

    return wrapper


Lang = Annotated[str | None, Field(description="ISO 639-1 code such as 'en', 'de' or 'ja'. Omit to auto-detect among the user's languages.")]
LangFilter = Annotated[str | None, Field(description="ISO 639-1 code such as 'en'; the voice's original language")]


def _resolve_voice(voice_id: str | None, lang: str) -> dict | None:
    if voice_id:
        v = voices.get(voice_id)
        if v is None:
            raise ValueError(f"unknown voice_id {voice_id!r}; use list_voices")
        return v
    default_id = voices.load_settings().get("default_voice", {}).get(lang)
    return voices.get(default_id) if default_id else None


def _audio_file(path: str) -> Path:
    p = Path(path).expanduser().resolve()
    if not p.is_file():
        raise ValueError(f"file not found: {p}")
    suffix = p.suffix.lower()
    if suffix in NATIVE_SUFFIXES:
        return p
    if suffix not in CONVERT_SUFFIXES:
        raise ValueError(f"unsupported audio type {p.suffix}; use one of {sorted(NATIVE_SUFFIXES | CONVERT_SUFFIXES)}")
    out = Path(tempfile.mkdtemp(prefix="voiceover-")) / "clip.wav"
    subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16", str(p), str(out)], check=True, capture_output=True, timeout=120)
    return out


def _available() -> list[str]:
    cloud_ids = [i for i in MODELS if is_cloud(i)] if cloud.api_key() else []
    return models.installed() + cloud_ids


def _model_ready(settings: dict) -> str:
    model_id = settings["model"]
    if is_cloud(model_id):
        if cloud.api_key() is None:
            raise ValueError(f"{MODELS[model_id]['name']} runs on Fish Audio's servers and needs an API key; add it in the Voiceover app (Settings) or pick a local model")
        return model_id
    if model_id not in models.installed():
        raise ValueError(f"the {MODELS[model_id]['name']} model is not downloaded yet; open the Voiceover app to finish setup")
    return model_id


@mcp.tool()
@tracked
def speak(
    text: Annotated[str, Field(description="Spoken script, already prepared per tts_guide ([cues] allowed).")],
    voice_id: Annotated[str | None, Field(description="Voice from list_voices. Omit for the language default.")] = None,
    language: Lang = None,
    temperature: Annotated[float | None, Field(ge=0.01, le=10.0, description="Omit to use the user's saved default. 1.0 = model default; lower = steadier, higher = more expressive; above ~1.3 glitches and babble get likely.")] = None,
    top_p: Annotated[float | None, Field(ge=0.01, le=1.0, description="Omit to use the user's saved default. 0.9 = model default; lower = safer, higher = livelier.")] = None,
    top_k: Annotated[int | None, Field(ge=1, le=4097, description="Local models only. Omit to use the user's saved default. Caps candidates for the main speech token per step (1-4097, 4097 = all); no cap is the model default. Below 30 can sound flat.")] = None,
    speed: Annotated[float | None, Field(ge=0.1, le=10.0, description="Omit to use the user's saved default. Time-stretch, pitch preserved; quality drops far from 1.0.")] = None,
    seed: Annotated[int | None, Field(description="Local models only. Omit to use the user's saved default. Same seed + text + voice + params reproduces a take.")] = None,
    clean: Annotated[bool | None, Field(description="Deterministic cleanup (strip markdown/code/URLs, spell digits). Omit for the saved default.")] = None,
    play: Annotated[bool | None, Field(description="Play through the computer's speakers while generating. Omit to use the autoplay setting (on by default).")] = None,
) -> dict:
    """Speak text aloud with the active Fish Audio model (local, or the Fish Audio cloud API if the user picked a cloud model). Prepare the text first (call tts_guide before the first voice-over in a conversation): short, no code/URLs/markdown, numbers as words, performed like a real person reacting to this moment, with an opening, arc, cues and ending that differ from your previous takes. Voice and sampling params default to what the user saved in the Voiceover app for the text's language (any voice can speak any language); pass them only when the user asks for something specific. Returns the saved WAV path and timings."""
    settings = voices.load_settings()
    model_id = _model_ready(settings)
    lang = language or detect_language(text, settings["languages"])
    saved = voices.params_for(settings, lang)
    temperature = saved["temperature"] if temperature is None else temperature
    top_p = saved["top_p"] if top_p is None else top_p
    top_k = saved["top_k"] if top_k is None else top_k
    speed = saved["speed"] if speed is None else speed
    seed = saved["seed"] if seed is None else seed
    clean = saved["clean"] if clean is None else clean
    spoken = _clean_text(text, lang) if clean else text
    voice = _resolve_voice(voice_id, lang)
    if play is None:
        play = bool(settings.get("autoplay", True))
    try:
        result = engine.synthesize(
            model_id,
            spoken,
            ref_audio=str(voices.speaking_ref(voice, settings)) if voice else None,
            ref_text=voice.get("ref_text") if voice else None,
            temperature=temperature,
            top_p=top_p,
            top_k=top_k,
            speed=speed,
            seed=seed,
            play=play,
            tag=(voice["id"][:12] if voice else "novoice"),
            reference_id=voice["id"] if voice and voice.get("source") != "custom" else None,
            language=lang,
        )
    except Cancelled:
        return {"cancelled": True}
    if is_cloud(model_id):
        threading.Thread(target=cloud.refresh_credit, daemon=True).start()
    result["url"] = f"http://{HOST}:{PORT}/audio/{result['name']}"
    result["language"] = lang
    result["voice"] = {"id": voice["id"], "title": voice["title"]} if voice else None
    result["text"] = spoken
    history.add(
        {
            "ts": datetime.now().isoformat(timespec="seconds"),
            "name": result["name"],
            "voice": result["voice"],
            "language": lang,
            "text": spoken,
            "duration_s": result["duration_s"],
            "generation_s": result["generation_s"],
            "model": model_id,
            "params": {"temperature": temperature, "top_p": top_p, "top_k": top_k, "speed": speed, "seed": seed},
        }
    )
    return result


@mcp.tool()
@tracked
def replay(name: Annotated[str | None, Field(description="Output file name from speak; omit for the most recent take.")] = None) -> dict:
    """Play a previously generated take again on the computer's speakers (default: the last one)."""
    item = None
    if name:
        if not OUTPUT_NAME_RE.fullmatch(name) or not (OUTPUT_DIR / name).is_file():
            raise ValueError(f"no such output {name!r}")
        item = {"name": name}
    else:
        item = history.last()
        if item is None:
            raise ValueError("nothing generated yet")
    engine.play_file(OUTPUT_DIR / item["name"])
    return {"playing": item["name"], "text": item.get("text", "")}


@mcp.tool()
@tracked
def stop() -> dict:
    """Stop current playback and cancel an in-progress generation."""
    return {"stopped": engine.stop()}


@mcp.tool()
@tracked
def tts_guide() -> str:
    """Full guide for turning any text into a spoken script for the active model: compression, normalization, cue syntax, how to perform it and vary every take, a direction palette, examples and sampling params. Call it before the first voice-over in a conversation."""
    return guide(_profile())


@mcp.tool()
@tracked
def clean_text(
    text: str,
    language: Lang = None,
    numbers_to_words: bool = True,
) -> dict:
    """Deterministic cleanup for TTS: removes code blocks, URLs, markdown, emojis; spells out digits. Keeps cue tags. Does not shorten or add expression - do that yourself per tts_guide."""
    lang = language or detect_language(text, voices.load_settings()["languages"])
    return {"language": lang, "text": _clean_text(text, lang, numbers_to_words)}


@mcp.tool()
@tracked
def list_voices(
    language: LangFilter = None,
    query: Annotated[str | None, Field(description="Words matched against title/description/tags, e.g. 'calm female narration'")] = None,
    tags: Annotated[list[str] | None, Field(description="All must match, e.g. ['male','deep']")] = None,
    limit: Annotated[int, Field(ge=1, le=200)] = 20,
    offset: Annotated[int, Field(ge=0)] = 0,
    sort: Annotated[str, Field(description="'uses' (popularity, default), 'likes' or 'title'")] = "uses",
) -> dict:
    """Search the local voice library (pulled from fish.audio + your custom clones). Sorted by popularity (uses) unless sort says otherwise."""
    total, items = voices.search(language, query, tags, limit, offset, sort)
    defaults = voices.load_settings().get("default_voice", {})
    return {"total": total, "defaults": defaults, "voices": [voices.public(v) for v in items]}


@mcp.tool()
@tracked
def get_voice(voice_id: str) -> dict:
    """Full details of one voice, including its reference transcript."""
    v = voices.get(voice_id)
    if v is None:
        raise ValueError(f"unknown voice_id {voice_id!r}")
    return voices.public(v, full=True)


@mcp.tool()
@tracked
def voice_tags(language: LangFilter = None) -> dict:
    """Most common voice tags (gender, age, style, use case) to help filter list_voices."""
    return {"tags": voices.tag_counts(language)}


@mcp.tool()
@tracked
def set_default_voice(language: Annotated[str, Field(description="One of the user's languages, e.g. 'en'")], voice_id: str) -> dict:
    """Set the voice used by speak when no voice_id is given for text in this language. Any voice can be used for any language."""
    s = voices.load_settings()
    if language not in s["languages"]:
        raise ValueError(f"language must be one of the configured languages {s['languages']}")
    v = voices.get(voice_id)
    if v is None:
        raise ValueError(f"unknown voice_id {voice_id!r}")
    s.setdefault("default_voice", {})[language] = voice_id
    voices.save_settings(s)
    return {"default_voice": s["default_voice"], "title": v["title"]}


@mcp.tool()
@tracked
def transcribe(
    audio_path: Annotated[str, Field(description="Local audio file (wav/mp3/flac/m4a/aac/aiff)")],
    language: Annotated[str | None, Field(description="ISO 639-1 code like 'en'; omit to auto-detect")] = None,
) -> dict:
    """Speech-to-text of a local audio file with Whisper large-v3-turbo (local)."""
    return engine.transcribe(str(_audio_file(audio_path)), language)


@mcp.tool()
@tracked
def add_voice(
    audio_path: Annotated[str, Field(description="Local clip, 10-30 s of clean speech, ideally 44.1 kHz")],
    title: str,
    language: Annotated[str, Field(description="ISO 639-1 code of the clip's language, e.g. 'en'")],
    transcript: Annotated[str | None, Field(description="Exact words in the clip; omit to transcribe with Whisper")] = None,
    description: str = "",
) -> dict:
    """Clone a voice from a local clip into the library (zero-shot; no training)."""
    if language not in LANGUAGE_NAMES:
        raise ValueError(f"language must be one of {sorted(LANGUAGE_NAMES)}")
    p = _audio_file(audio_path)
    text = transcript or engine.transcribe(str(p), language)["text"]
    v = voices.add_custom(p.read_bytes(), p.suffix.lower(), title, language, text, description)
    return voices.public(v, full=True)


@mcp.tool()
def status() -> dict:
    """Active model, load state, memory, defaults and library size."""
    lib = voices.all_voices()
    settings = voices.load_settings()
    return {
        **engine.status(),
        "model": MODELS[settings["model"]]["name"],
        "cloud": is_cloud(settings["model"]),
        "languages": settings["languages"],
        "voices": voices.library_counts(),
        "defaults": settings.get("default_voice", {}),
    }


@mcp.resource("voiceover://guide", name="tts_guide", mime_type="text/markdown")
def guide_resource() -> str:
    """How to prepare text for voice-over with the active model."""
    return guide(_profile())


@mcp.prompt(name="voice_over", title="Voice over the last message")
def voice_over_prompt(what: str = "", voice: str = "") -> str:
    """Voice over your previous reply (or the given text) with the local Fish Audio model."""
    target = f"this text:\n\n{what}" if what else "your previous reply in this conversation"
    v = f" Use voice '{voice}' (find its id with list_voices if needed)." if voice else ""
    return (
        f"Voice over {target}.{v} Rewrite it as a short spoken script per the voiceover server's guide "
        "(compress, drop code/URLs/markdown, numbers as words, an expressive performance), then call the speak tool. "
        "Reply with one short line when done."
    )


@mcp.custom_route("/audio/{name}", methods=["GET"])
async def audio(request: Request) -> Response:
    name = request.path_params["name"]
    if not OUTPUT_NAME_RE.fullmatch(name) or not (OUTPUT_DIR / name).is_file():
        return Response(status_code=404)
    return FileResponse(OUTPUT_DIR / name, media_type="audio/wav")


@mcp.custom_route("/voices/{voice_id}/sample", methods=["GET"])
async def voice_sample(request: Request) -> Response:
    v = voices.get(request.path_params["voice_id"])
    if v is None or not voices.ref_audio_path(v).is_file():
        return Response(status_code=404)
    clean = voices.clean_ref_path(v)
    path = clean if request.query_params.get("clean") == "1" and clean.is_file() else voices.ref_audio_path(v)
    return FileResponse(path, headers={"Cache-Control": "no-cache"})


@mcp.custom_route("/voices/{voice_id}/cover", methods=["GET"])
async def voice_cover(request: Request) -> Response:
    v = voices.get(request.path_params["voice_id"])
    p = voices.cover_path(v) if v else None
    if p is None or not p.is_file():
        return Response(status_code=404)
    return FileResponse(p, media_type="image/webp", headers={"Cache-Control": "max-age=86400"})


@mcp.custom_route("/health", methods=["GET"])
async def health(request: Request) -> Response:
    return JSONResponse({"ok": True})


ALLOWED_HOSTS = {f"127.0.0.1:{PORT}", f"localhost:{PORT}"}
ALLOWED_ORIGINS = {f"http://{h}" for h in ALLOWED_HOSTS}


def _admin_guard(request: Request) -> Response | None:
    if request.headers.get("host") not in ALLOWED_HOSTS:
        return Response(status_code=403)
    origin = request.headers.get("origin")
    if origin and origin not in ALLOWED_ORIGINS:
        return Response(status_code=403)
    if request.method == "POST" and request.headers.get("x-voiceover") != "1":
        return Response(status_code=403)
    return None


def _tail(path: Path, n: int) -> list[str]:
    if not path.exists():
        return []
    with path.open("rb") as f:
        f.seek(0, os.SEEK_END)
        size = f.tell()
        f.seek(max(0, size - 256 * 1024))
        lines = f.read().decode("utf-8", "replace").splitlines()
    return lines[-n:]


class Job:
    def __init__(self, kind: str, label: str, args: list[str], on_success=None) -> None:
        self.kind = kind
        self.label = label
        self.args = args
        self.on_success = on_success
        self.lines: deque[str] = deque(maxlen=200)
        self.phase = label
        self.done = 0
        self.total = 0
        self.state = "running"
        self.error: str | None = None
        self.started = time.time()
        self.finished: float | None = None
        self._proc: subprocess.Popen | None = None

    def start(self) -> None:
        env = {**os.environ, "PYTHONUNBUFFERED": "1"}
        self._proc = subprocess.Popen(
            [sys.executable, "-m", *self.args],
            cwd=Path(__file__).resolve().parent.parent,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
        )
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        for raw in self._proc.stdout:
            line = raw.rstrip()
            if line.startswith("@progress "):
                try:
                    self.done, self.total = (int(x) for x in line.split()[1:3])
                except ValueError:
                    pass
                continue
            if line.startswith("@phase "):
                self.phase = line[7:]
            if line:
                self.lines.append(line)
                log.info("[%s] %s", self.kind, line)
        code = self._proc.wait()
        self.finished = time.time()
        if self.state == "cancelled":
            return
        if code == 0:
            self.state = "done"
            if self.on_success:
                try:
                    self.on_success()
                except Exception as e:
                    self.state, self.error = "failed", str(e)
        else:
            self.state = "failed"
            self.error = next((l for l in reversed(self.lines) if l.strip()), f"exit code {code}")

    def cancel(self) -> None:
        if self.state == "running" and self._proc is not None:
            self.state = "cancelled"
            self._proc.terminate()

    @property
    def running(self) -> bool:
        return self.state == "running"

    def public(self) -> dict:
        return {
            "kind": self.kind,
            "label": self.label,
            "phase": self.phase,
            "state": self.state,
            "done": self.done,
            "total": self.total,
            "error": self.error,
            "lines": list(self.lines)[-12:],
            "elapsed_s": round((self.finished or time.time()) - self.started),
        }


jobs: dict[str, Job] = {}


def _start_job(job: Job) -> JSONResponse | None:
    current = jobs.get(job.kind)
    if current is not None and current.running:
        return JSONResponse({"error": f"{current.label} is already running"}, status_code=409)
    jobs[job.kind] = job
    job.start()
    return None


def _activate_model(model_id: str) -> None:
    s = voices.load_settings()
    s["model"] = model_id
    voices.save_settings(s)
    _refresh_instructions()
    if is_cloud(model_id):
        threading.Thread(target=engine.unload, daemon=True).start()
    else:
        threading.Thread(target=engine.preload, args=(model_id,), daemon=True).start()


@mcp.custom_route("/admin/state", methods=["GET"])
async def admin_state(request: Request) -> Response:
    if (denied := _admin_guard(request)) is not None:
        return denied
    settings = voices.load_settings()
    lib = voices.all_voices()
    defaults = {
        lang: ({"id": vid, "title": lib[vid]["title"]} if vid in lib else None)
        for lang, vid in settings.get("default_voice", {}).items()
        if lang in settings["languages"]
    }
    return JSONResponse(
        {
            "server": {
                "pid": os.getpid(),
                "version": VERSION,
                "build": BUILD,
                "uptime_s": round(time.time() - STARTED),
                "endpoint": f"http://{HOST}:{PORT}/mcp",
                "launchd": os.environ.get("XPC_SERVICE_NAME") == LAUNCHD_LABEL,
                "tts_model": MODELS[settings["model"]].get("api_model") or MODELS[settings["model"]]["repo"],
                "stt_model": STT_MODEL,
                "home": str(HOME),
                "output_dir": str(OUTPUT_DIR),
                "log_file": str(LOG_FILE),
                "ram_gb": round(ram_gb(), 1),
            },
            "engine": engine.status(),
            "settings": {
                "autoplay": bool(settings.get("autoplay", True)),
                "defaults": defaults,
                "params": voices.all_params(settings),
                "model_defaults": voices.default_params(settings["model"]),
                "denoise": settings.get("denoise", []),
                "model": settings["model"],
                "languages": settings["languages"],
                "library_languages": settings["library_languages"],
                "voices_per_language": int(settings["voices_per_language"]),
            },
            "models": {
                "catalog": CATALOG["models"],
                "installed": _available(),
                "recommended": recommended_model(),
            },
            "cloud": cloud.info(),
            "language_names": LANGUAGE_NAMES,
            "jobs": {k: j.public() for k, j in jobs.items()},
            "voices": voices.library_counts(),
            "activity": activity.recent(60),
            "history": history.recent(40),
        }
    )


@mcp.custom_route("/admin/logs", methods=["GET"])
async def admin_logs(request: Request) -> Response:
    if (denied := _admin_guard(request)) is not None:
        return denied
    n = min(max(int(request.query_params.get("n", "300") or 300), 10), 3000)
    return JSONResponse({"lines": _tail(LOG_FILE, n), "file": str(LOG_FILE)})


@mcp.custom_route("/admin/action", methods=["POST"])
async def admin_action(request: Request) -> Response:
    if (denied := _admin_guard(request)) is not None:
        return denied
    body = await request.json()
    action = body.get("action")
    settings = voices.load_settings()
    if action == "preload":
        try:
            model_id = _model_ready(settings)
        except ValueError as e:
            return JSONResponse({"error": str(e)}, status_code=400)
        threading.Thread(target=engine.preload, args=(model_id,), daemon=True).start()
    elif action == "unload":
        threading.Thread(target=engine.unload, daemon=True).start()
    elif action == "stop":
        engine.stop()
    elif action == "autoplay":
        settings["autoplay"] = bool(body.get("value"))
        voices.save_settings(settings)
    elif action == "params":
        lang = body.get("language")
        if lang not in settings["languages"]:
            return JSONResponse({"error": "bad language"}, status_code=400)
        try:
            params = voices.validate_params(body.get("params") or {}, settings["model"])
        except (TypeError, ValueError) as e:
            return JSONResponse({"error": str(e)}, status_code=400)
        voices.set_params(settings, lang, params)
        voices.save_settings(settings)
    elif action == "default_voice":
        lang = body.get("language")
        vid = body.get("voice_id")
        if lang not in settings["languages"] or (vid is not None and voices.get(str(vid)) is None):
            return JSONResponse({"error": "bad language or voice_id"}, status_code=400)
        settings.setdefault("default_voice", {})[lang] = vid
        voices.save_settings(settings)
    elif action == "denoise":
        v = voices.get(str(body.get("voice_id", "")))
        if v is None:
            return JSONResponse({"error": "unknown voice_id"}, status_code=400)
        enabled = bool(body.get("enabled"))
        if enabled and not voices.clean_ref_path(v).is_file():
            try:
                await asyncio.to_thread(engine.denoise, voices.ref_audio_path(v), voices.clean_ref_path(v))
            except Exception as e:
                log.exception("denoise failed")
                return JSONResponse({"error": f"denoise failed: {e}"}, status_code=500)
        settings = voices.load_settings()
        ids = [i for i in settings.get("denoise", []) if i != v["id"]]
        settings["denoise"] = ids + [v["id"]] if enabled else ids
        voices.save_settings(settings)
    elif action == "model":
        model_id = body.get("model_id")
        if model_id not in MODELS:
            return JSONResponse({"error": "unknown model"}, status_code=400)
        if is_cloud(model_id) and cloud.api_key() is None:
            return JSONResponse({"error": "add a Fish Audio API key first"}, status_code=400)
        if model_id in _available():
            _activate_model(model_id)
        else:
            on_done = (lambda: _activate_model(model_id)) if body.get("activate", True) else None
            busy = _start_job(Job("download", f"Downloading {MODELS[model_id]['name']}", ["voiceover.models", "download", model_id], on_done))
            if busy:
                return busy
    elif action == "delete_model":
        model_id = body.get("model_id")
        if model_id not in MODELS or is_cloud(model_id) or model_id == settings["model"]:
            return JSONResponse({"error": "unknown, cloud or active model"}, status_code=400)
        await asyncio.to_thread(models.delete, model_id)
    elif action == "languages":
        for key in ("languages", "library_languages"):
            if key not in body:
                continue
            langs = [l for l in dict.fromkeys(body.get(key) or []) if l in LANGUAGE_NAMES]
            if not langs:
                return JSONResponse({"error": "pick at least one language"}, status_code=400)
            settings[key] = langs
        if body.get("voices_per_language") is not None:
            n = int(body["voices_per_language"])
            if not 10 <= n <= 1000:
                return JSONResponse({"error": "voices per language must be 10-1000"}, status_code=400)
            settings["voices_per_language"] = n
        voices.save_settings(settings)
    elif action == "pull_voices":
        n = settings["voices_per_language"]
        busy = _start_job(Job("pull", f"Updating voice library ({n} per language)", ["voiceover.pull_voices"]))
        if busy:
            return busy
    elif action == "cancel_job":
        job = jobs.get(str(body.get("kind")))
        if job is not None:
            job.cancel()
    elif action == "play":
        name = str(body.get("name", ""))
        if not OUTPUT_NAME_RE.fullmatch(name) or not (OUTPUT_DIR / name).is_file():
            return JSONResponse({"error": "no such file"}, status_code=404)
        try:
            engine.play_file(OUTPUT_DIR / name)
        except RuntimeError as e:
            return JSONResponse({"error": str(e)}, status_code=409)
    elif action == "cloud_key":
        key = str(body.get("key") or "").strip()
        if key and (len(key) > 256 or not key.isascii() or not key.isprintable() or " " in key):
            return JSONResponse({"error": "that doesn't look like a Fish Audio API key"}, status_code=400)
        if key:
            try:
                credit = await asyncio.to_thread(cloud.check_key, key)
            except cloud.CloudError as e:
                return JSONResponse({"error": str(e)}, status_code=400)
            cloud.save_key(key)
            cloud.credit_state.update(credit, error=None)
        else:
            cloud.save_key(None)
    elif action == "cloud_credit":
        await asyncio.to_thread(cloud.refresh_credit)
    elif action == "restart":
        threading.Timer(0.5, lambda: os._exit(0)).start()
    else:
        return JSONResponse({"error": f"unknown action {action!r}"}, status_code=400)
    activity.add(f"admin:{action}", 0, True)
    return JSONResponse({"ok": True})


def app():
    return mcp.streamable_http_app(
        json_response=True,
        stateless_http=True,
        host=HOST,
        transport_security=TransportSecuritySettings(
            enable_dns_rebinding_protection=True,
            allowed_hosts=sorted(ALLOWED_HOSTS),
            allowed_origins=sorted(ALLOWED_ORIGINS),
        ),
    )


def _log_to_file() -> None:
    LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
    if LOG_FILE.exists() and LOG_FILE.stat().st_size > 20 * 2**20:
        LOG_FILE.replace(LOG_FILE.with_suffix(".log.1"))
    fd = os.open(LOG_FILE, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    os.dup2(fd, 1)
    os.dup2(fd, 2)
    os.close(fd)


def main() -> None:
    if not sys.stderr.isatty():
        _log_to_file()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    log.info("voiceover %s, home %s, python %s", VERSION, HOME, sys.executable)
    threading.Thread(target=cloud.refresh_credit, daemon=True).start()
    uvicorn.run(app(), host=HOST, port=PORT, log_level="info", access_log=False)


if __name__ == "__main__":
    main()
