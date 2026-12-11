"""Fish Audio cloud TTS (api.fish.audio) with the user's own API key."""

import json
import logging
import os
import struct
import threading
import time
from collections.abc import Iterator

import httpx
import numpy as np

from .config import FISH_KEY_FILE, VERSION

log = logging.getLogger("voiceover.cloud")

API = "https://api.fish.audio"
SAMPLE_RATE = 44100
RETRY_DELAYS = (1, 2, 4)
KEY_PAGE = "https://fish.audio/app/api-keys/"

_client = httpx.Client(base_url=API, timeout=httpx.Timeout(120, connect=10), headers={"User-Agent": f"voiceover-local/{VERSION}"})
_credit_lock = threading.Lock()
credit_state: dict = {}


class CloudError(ValueError):
    pass


def api_key() -> str | None:
    env = os.environ.get("FISH_API_KEY", "").strip()
    if env:
        return env
    try:
        return FISH_KEY_FILE.read_text().strip() or None
    except FileNotFoundError:
        return None


def save_key(key: str | None) -> None:
    if not key:
        FISH_KEY_FILE.unlink(missing_ok=True)
        credit_state.clear()
        return
    FISH_KEY_FILE.parent.mkdir(parents=True, exist_ok=True)
    tmp = FISH_KEY_FILE.with_name(FISH_KEY_FILE.name + ".part")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(key)
    tmp.replace(FISH_KEY_FILE)


def info() -> dict:
    key = api_key()
    return {
        "key_set": key is not None,
        "key_hint": f"…{key[-4:]}" if key and len(key) > 8 else None,
        "from_env": bool(os.environ.get("FISH_API_KEY", "").strip()),
        "key_page": KEY_PAGE,
        **credit_state,
    }


def _auth(key: str) -> dict:
    return {"Authorization": f"Bearer {key}"}


def _error(r: httpx.Response) -> CloudError:
    try:
        body = r.json()
        detail = body.get("message") or body.get("reason") or ""
    except ValueError:
        detail = r.text[:200]
    if r.status_code == 401:
        return CloudError("Fish Audio rejected the API key; check it in the Voiceover app (Settings)")
    if r.status_code == 402:
        if r.headers.get("x-fish-error-code") == "api_key_spend_limit_exceeded":
            return CloudError("the Fish Audio API key reached its spend limit; raise it at fish.audio or switch to a free cloud model in the Voiceover app")
        return CloudError("no Fish Audio API credit for this model; top up at fish.audio or switch to a free cloud model in the Voiceover app")
    if r.status_code == 429:
        return CloudError("Fish Audio is rate limiting this key (too many requests at once, or the free model's fair-use limit); retry in a minute")
    return CloudError(f"Fish Audio API error {r.status_code}: {detail}".rstrip(": "))


def check_key(key: str) -> dict:
    try:
        r = _client.get("/wallet/self/api-credit", headers=_auth(key), timeout=15)
    except httpx.TransportError as e:
        raise CloudError(f"can't reach Fish Audio: {e}") from e
    if r.status_code == 403:
        return {"balance": None, "balance_status": None, "checked": int(time.time()), "note": "this key can't read billing, so the credit balance isn't shown"}
    if r.status_code != 200:
        raise _error(r)
    d = r.json()
    return {"balance": d.get("available_credit") or d.get("credit"), "balance_status": d.get("balance_status"), "checked": int(time.time()), "note": None}


def refresh_credit() -> None:
    key = api_key()
    if key is None:
        return
    with _credit_lock:
        try:
            credit_state.update(check_key(key), error=None)
        except CloudError as e:
            credit_state["error"] = str(e)


def _pack(obj) -> bytes:
    if obj is None:
        return b"\xc0"
    if obj is True or obj is False:
        return b"\xc3" if obj else b"\xc2"
    if isinstance(obj, int):
        return struct.pack("B", obj) if 0 <= obj < 128 else b"\xd3" + struct.pack(">q", obj)
    if isinstance(obj, float):
        return b"\xcb" + struct.pack(">d", obj)
    if isinstance(obj, str):
        data = obj.encode()
        n = len(data)
        head = struct.pack("B", 0xA0 | n) if n < 32 else b"\xd9" + struct.pack("B", n) if n < 256 else b"\xda" + struct.pack(">H", n) if n < 65536 else b"\xdb" + struct.pack(">I", n)
        return head + data
    if isinstance(obj, bytes):
        n = len(obj)
        head = b"\xc4" + struct.pack("B", n) if n < 256 else b"\xc5" + struct.pack(">H", n) if n < 65536 else b"\xc6" + struct.pack(">I", n)
        return head + obj
    if isinstance(obj, list):
        head = struct.pack("B", 0x90 | len(obj)) if len(obj) < 16 else b"\xdc" + struct.pack(">H", len(obj))
        return head + b"".join(_pack(x) for x in obj)
    if isinstance(obj, dict):
        head = struct.pack("B", 0x80 | len(obj)) if len(obj) < 16 else b"\xde" + struct.pack(">H", len(obj))
        return head + b"".join(_pack(k) + _pack(v) for k, v in obj.items())
    raise TypeError(f"can't pack {type(obj).__name__}")


def synthesize(
    api_model: str,
    text: str,
    *,
    reference_id: str | None,
    ref_audio: bytes | None,
    ref_text: str | None,
    temperature: float | None,
    top_p: float | None,
    speed: float,
    language: str | None,
) -> Iterator[np.ndarray]:
    key = api_key()
    if key is None:
        raise CloudError("this model runs on Fish Audio's servers and needs an API key; add it in the Voiceover app (Settings) or pick a local model")
    payload: dict = {"text": text, "format": "pcm", "sample_rate": SAMPLE_RATE, "normalize": True}
    if language:
        payload["language"] = language
    if temperature is not None:
        payload["temperature"] = float(temperature)
    if top_p is not None:
        payload["top_p"] = float(top_p)
    if abs(speed - 1.0) > 1e-3:
        payload["prosody"] = {"speed": float(speed)}
    if reference_id:
        payload["reference_id"] = reference_id
    if ref_audio and not reference_id:
        payload["references"] = [{"audio": ref_audio, "text": ref_text or ""}]
        body, ctype = _pack(payload), "application/msgpack"
    else:
        body, ctype = json.dumps(payload).encode(), "application/json"
    headers = {**_auth(key), "model": api_model, "Content-Type": ctype}

    for attempt in range(len(RETRY_DELAYS) + 1):
        started = False
        try:
            with _client.stream("POST", "/v1/tts", content=body, headers=headers) as r:
                if r.status_code == 200:
                    rest = b""
                    for chunk in r.iter_bytes():
                        data = rest + chunk
                        n = len(data) - len(data) % 2
                        rest = data[n:]
                        if n:
                            started = True
                            yield np.frombuffer(data[:n], "<i2").astype(np.float32) / 32768.0
                    return
                r.read()
                if (r.status_code == 429 or r.status_code >= 500) and attempt < len(RETRY_DELAYS):
                    log.warning("Fish Audio returned %s, retrying in %ss", r.status_code, RETRY_DELAYS[attempt])
                    time.sleep(RETRY_DELAYS[attempt])
                    continue
                raise _error(r)
        except httpx.TransportError as e:
            if started or attempt >= len(RETRY_DELAYS):
                raise CloudError(f"lost the connection to Fish Audio: {e}") from e
            log.warning("Fish Audio request failed (%s), retrying in %ss", e, RETRY_DELAYS[attempt])
            time.sleep(RETRY_DELAYS[attempt])
