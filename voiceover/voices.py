import json
import re
import secrets
import threading
from pathlib import Path

from . import models
from .config import CUSTOM_VOICES_DIR, LANGUAGE_NAMES, MODELS, SETTINGS_FILE, VOICE_INDEX, VOICES_DIR, recommended_model

ID_RE = re.compile(r"(?:[0-9a-f]{32}|custom-[0-9a-f]{12})")

_lock = threading.Lock()
_cache: dict = {"mtime": None, "voices": {}}


def _load_library() -> dict[str, dict]:
    mtime = VOICE_INDEX.stat().st_mtime if VOICE_INDEX.exists() else None
    if mtime != _cache["mtime"]:
        voices = {}
        if VOICE_INDEX.exists():
            for v in json.loads(VOICE_INDEX.read_text()):
                voices[v["id"]] = v
        _cache.update(mtime=mtime, voices=voices)
    return _cache["voices"]


def _load_custom() -> dict[str, dict]:
    out = {}
    if CUSTOM_VOICES_DIR.exists():
        for meta in CUSTOM_VOICES_DIR.glob("*/meta.json"):
            v = json.loads(meta.read_text())
            out[v["id"]] = v
    return out


def all_voices() -> dict[str, dict]:
    with _lock:
        return {**_load_library(), **_load_custom()}


def get(voice_id: str) -> dict | None:
    if not ID_RE.fullmatch(voice_id or ""):
        return None
    return all_voices().get(voice_id)


def ref_audio_path(voice: dict) -> Path:
    base = CUSTOM_VOICES_DIR if voice.get("source") == "custom" else VOICES_DIR
    return base / voice["ref_audio"]


def clean_ref_path(voice: dict) -> Path:
    return ref_audio_path(voice).with_name("ref.clean.wav")


def speaking_ref(voice: dict, settings: dict) -> Path:
    clean = clean_ref_path(voice)
    if voice["id"] in settings.get("denoise", []) and clean.is_file():
        return clean
    return ref_audio_path(voice)


def cover_path(voice: dict) -> Path | None:
    if not voice.get("cover"):
        return None
    return VOICES_DIR / voice["cover"]


def public(voice: dict, full: bool = False) -> dict:
    keys = ["id", "title", "language", "description", "tags", "author", "uses", "likes", "source"]
    out = {k: voice.get(k) for k in keys}
    out["has_cover"] = bool(voice.get("cover"))
    if full:
        out["ref_text"] = voice.get("ref_text")
        out["languages"] = voice.get("languages")
    return out


def search(
    language: str | None = None,
    query: str | None = None,
    tags: list[str] | None = None,
    limit: int = 20,
    offset: int = 0,
    sort: str = "uses",
) -> tuple[int, list[dict]]:
    voices = list(all_voices().values())
    if language:
        voices = [v for v in voices if v.get("language") == language or language in (v.get("languages") or [])]
    if tags:
        want = {t.lower() for t in tags}
        voices = [v for v in voices if want <= {t.lower() for t in v.get("tags") or []}]
    if query:
        terms = query.lower().split()

        def hay(v: dict) -> str:
            return " ".join([v.get("title", ""), v.get("description", ""), " ".join(v.get("tags") or [])]).lower()

        voices = [v for v in voices if all(t in hay(v) for t in terms)]
    if sort == "title":
        voices.sort(key=lambda v: (v.get("source") != "custom", (v.get("title") or "").lower()))
    else:
        field = "likes" if sort == "likes" else "uses"
        voices.sort(key=lambda v: (v.get("source") != "custom", -(v.get(field) or 0)))
    return len(voices), voices[offset : offset + limit]


def tag_counts(language: str | None = None, top: int = 60) -> list[tuple[str, int]]:
    counts: dict[str, int] = {}
    for v in all_voices().values():
        if language and v.get("language") != language:
            continue
        for t in v.get("tags") or []:
            counts[t.lower()] = counts.get(t.lower(), 0) + 1
    return sorted(counts.items(), key=lambda kv: -kv[1])[:top]


def add_custom(audio_bytes: bytes, suffix: str, title: str, language: str, ref_text: str, description: str) -> dict:
    vid = f"custom-{secrets.token_hex(6)}"
    d = CUSTOM_VOICES_DIR / vid
    d.mkdir(parents=True, exist_ok=False)
    (d / f"ref{suffix}").write_bytes(audio_bytes)
    voice = {
        "id": vid,
        "title": title,
        "description": description,
        "tags": ["custom"],
        "languages": [language],
        "language": language,
        "author": "me",
        "likes": 0,
        "uses": 0,
        "ref_text": ref_text,
        "ref_audio": f"{vid}/ref{suffix}",
        "source": "custom",
    }
    (d / "meta.json").write_text(json.dumps(voice, ensure_ascii=False, indent=1))
    return voice


PARAM_LIMITS = {"temperature": (0.01, 10.0), "top_p": (0.01, 1.0), "top_k": (1, 4097), "speed": (0.1, 10.0)}
DEFAULT_SETTINGS = {
    "model": None,
    "languages": ["en"],
    "library_languages": ["en"],
    "voices_per_language": 200,
    "default_voice": {},
    "autoplay": True,
    "params": {},
    "denoise": [],
}


def default_params(model_id: str) -> dict:
    return {**models.profile(model_id).defaults, "speed": 1.0, "seed": None, "clean": True}


def load_settings() -> dict:
    s = json.loads(json.dumps(DEFAULT_SETTINGS))
    if SETTINGS_FILE.exists():
        s.update(json.loads(SETTINGS_FILE.read_text()))
    if s["model"] not in MODELS:
        s["model"] = recommended_model()
    s["languages"] = [l for l in s["languages"] if l in LANGUAGE_NAMES] or ["en"]
    s["library_languages"] = [l for l in s["library_languages"] if l in LANGUAGE_NAMES] or ["en"]
    return s


def library_counts() -> dict[str, int]:
    counts: dict[str, int] = {}
    for v in all_voices().values():
        key = "custom" if v.get("source") == "custom" else v.get("language") or "?"
        counts[key] = counts.get(key, 0) + 1
    return counts


def model_family(settings: dict) -> str:
    return MODELS[settings["model"]]["family"]


def params_for(settings: dict, lang: str) -> dict:
    family = settings["params"].get(model_family(settings)) or {}
    return {**default_params(settings["model"]), **(family.get(lang) or {})}


def all_params(settings: dict) -> dict:
    return {lang: params_for(settings, lang) for lang in settings["languages"]}


def set_params(settings: dict, lang: str, params: dict) -> None:
    settings["params"].setdefault(model_family(settings), {})[lang] = params


def validate_params(raw: dict, model_id: str) -> dict:
    defaults = default_params(model_id)
    limits = {**PARAM_LIMITS, **models.profile(model_id).limits}
    out = dict(defaults)
    for key in defaults:
        if key not in raw:
            continue
        v = raw[key]
        if v is None or v == "":
            out[key] = None if key in ("top_k", "seed") else defaults[key]
            continue
        if key == "clean":
            out[key] = bool(v)
        elif key in ("top_k", "seed"):
            out[key] = int(v)
        else:
            out[key] = float(v)
        if key in limits and out[key] is not None:
            lo, hi = limits[key]
            if not lo <= out[key] <= hi:
                raise ValueError(f"{key} must be between {lo} and {hi}")
    return out


def save_settings(settings: dict) -> None:
    SETTINGS_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = SETTINGS_FILE.with_suffix(".json.part")
    tmp.write_text(json.dumps(settings, ensure_ascii=False, indent=1))
    tmp.replace(SETTINGS_FILE)
