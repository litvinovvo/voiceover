import gc
import json
import logging
import threading
import time
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path

import mlx.core as mx
import numpy as np
from audiotsm import wsola
from audiotsm.io.array import ArrayReader, ArrayWriter
from mlx_audio.audio_io import write as write_audio

from .config import (
    FILE_PAD_END_S,
    FILE_PAD_START_S,
    HISTORY_FILE,
    IDLE_UNLOAD_SECONDS,
    MAX_OUTPUT_FILES,
    OUTPUT_DIR,
    PLAY_LEAD_IN_S,
    PLAY_TAIL_S,
    DENOISE_MODEL,
    MODELS,
    STT_MODEL,
    is_cloud,
)
from . import cloud
from .models import profile
from .player import Speaker

log = logging.getLogger("voiceover.engine")

MAX_TEXT_CHARS = 8000


class Cancelled(Exception):
    pass


class FifoLock:
    def __init__(self) -> None:
        self._cv = threading.Condition()
        self._next = 0
        self._serving = 0

    def __enter__(self) -> None:
        with self._cv:
            ticket = self._next
            self._next += 1
            self._cv.wait_for(lambda: self._serving == ticket)

    def __exit__(self, *_exc) -> None:
        with self._cv:
            self._serving += 1
            self._cv.notify_all()

    @property
    def waiting(self) -> int:
        with self._cv:
            return max(self._next - self._serving - 1, 0)


def silence(seconds: float, sr: int) -> np.ndarray:
    return np.zeros(int(seconds * sr), dtype=np.float32)


def time_stretch(audio: np.ndarray, speed: float) -> np.ndarray:
    if abs(speed - 1.0) < 1e-3:
        return audio
    reader = ArrayReader(audio[np.newaxis, :].astype(np.float32))
    writer = ArrayWriter(1)
    wsola(1, speed=speed).run(reader, writer)
    return writer.data[0].astype(np.float32)


class Engine:
    def __init__(self) -> None:
        self._tts = None
        self._tts_id: str | None = None
        self._stt = None
        self._denoiser = None
        self._load_lock = threading.Lock()
        self._gen_lock = FifoLock()
        self._mlx = ThreadPoolExecutor(max_workers=1, thread_name_prefix="mlx")
        self._epoch = 0
        self.speaker = Speaker(PLAY_LEAD_IN_S, PLAY_TAIL_S)
        self._last_used = time.monotonic()
        self.busy = False
        self.loading: str | None = None
        threading.Thread(target=self._idle_watch, daemon=True).start()

    def _on_mlx(self, fn, *args):
        # MLX streams and models are bound to the thread that created them, so all model work runs on one thread.
        return self._mlx.submit(fn, *args).result()

    def status(self) -> dict:
        return {
            "tts_loaded": self._tts is not None,
            "tts_model": self._tts_id if self._tts is not None else None,
            "loading": self.loading,
            "stt_loaded": self._stt is not None,
            "busy": self.busy,
            "queued": self._gen_lock.waiting,
            "playing": self.speaker.playing,
            "idle_seconds": round(time.monotonic() - self._last_used),
            "idle_unload_seconds": IDLE_UNLOAD_SECONDS,
            "active_memory_gb": round(mx.get_active_memory() / 1e9, 1),
        }

    def _idle_watch(self) -> None:
        while True:
            time.sleep(30)
            if self.busy or (self._tts is None and self._stt is None):
                continue
            if time.monotonic() - self._last_used > IDLE_UNLOAD_SECONDS:
                self.unload()

    def unload(self) -> None:
        with self._gen_lock:
            self._on_mlx(self._unload)

    def _unload(self) -> None:
        with self._load_lock:
            if self._tts is None and self._stt is None and self._denoiser is None:
                return
            self._tts = None
            self._tts_id = None
            self._stt = None
            self._denoiser = None
            gc.collect()
            mx.clear_cache()
            log.info("models unloaded")

    def preload(self, model_id: str) -> None:
        if is_cloud(model_id):
            return
        with self._gen_lock:
            self.busy = True
            try:
                self._on_mlx(self.tts, model_id)
            finally:
                self.busy = False
                self._last_used = time.monotonic()

    def tts(self, model_id: str):
        with self._load_lock:
            if self._tts is not None and self._tts_id != model_id:
                self._tts = None
                gc.collect()
                mx.clear_cache()
                log.info("unloaded %s to switch to %s", self._tts_id, model_id)
            if self._tts is None:
                from mlx_audio.tts.utils import load_model

                t = time.perf_counter()
                self.loading = model_id
                try:
                    self._tts = load_model(MODELS[model_id]["repo"])
                finally:
                    self.loading = None
                self._tts_id = model_id
                log.info("TTS %s loaded in %.1fs", model_id, time.perf_counter() - t)
            return self._tts

    def stt(self):
        with self._load_lock:
            if self._stt is None:
                from mlx_audio.stt.utils import load_model

                t = time.perf_counter()
                self._stt = load_model(STT_MODEL)
                log.info("STT loaded in %.1fs", time.perf_counter() - t)
            return self._stt

    def denoise(self, src: Path, dst: Path) -> None:
        self._on_mlx(self._denoise, src, dst)

    def _denoise(self, src: Path, dst: Path) -> None:
        from mlx_audio.audio_io import read
        from scipy.signal import resample_poly

        with self._load_lock:
            if self._denoiser is None:
                from mlx_audio.sts import load

                self._denoiser = load(DENOISE_MODEL)
            model = self._denoiser
        audio, sr = read(str(src))
        if audio.ndim > 1:
            audio = audio.mean(axis=int(np.argmin(audio.shape)))
        audio = resample_poly(np.asarray(audio, np.float32), 48000, sr).astype(np.float32)
        clean = np.asarray(model.generate(audio, sample_rate=48000).audio, np.float32)
        tmp = dst.with_name(dst.stem + ".tmp.wav")
        write_audio(str(tmp), clean, 48000)
        tmp.replace(dst)
        log.info("denoised %s", src.parent.name)

    def stop(self) -> bool:
        self._epoch += 1
        return self.speaker.flush()

    def play_file(self, path: Path) -> None:
        from mlx_audio.audio_io import read

        audio, sr = read(str(path))
        if audio.ndim > 1:
            audio = audio.mean(axis=1)
        if not self.speaker.begin(sr, streaming=False, interrupt=True):
            raise RuntimeError("no audio output device available")
        self.speaker.queue(audio)
        self.speaker.finish()

    def synthesize(
        self,
        model_id: str,
        text: str,
        ref_audio: str | None,
        ref_text: str | None,
        temperature: float | None,
        top_p: float | None,
        top_k: int | None,
        speed: float,
        seed: int | None,
        play: bool,
        tag: str,
        reference_id: str | None = None,
        language: str | None = None,
    ) -> dict:
        if not text.strip():
            raise ValueError("text is empty")
        if len(text) > MAX_TEXT_CHARS:
            raise ValueError(f"text is {len(text)} chars; limit is {MAX_TEXT_CHARS}. Compress it first.")
        if not 0.1 <= speed <= 10.0:
            raise ValueError("speed must be between 0.1 and 10")

        epoch = self._epoch
        with self._gen_lock:
            if self._epoch != epoch:
                raise Cancelled()
            self.busy = True
            try:
                args = (model_id, text, ref_audio, ref_text, reference_id, language, temperature, top_p, top_k, speed, seed, play, epoch)
                if is_cloud(model_id):
                    audio, sr, gen_s, first_audio, play = self._generate(*args)
                else:
                    audio, sr, gen_s, first_audio, play = self._on_mlx(self._generate, *args)
            finally:
                self.busy = False
                self._last_used = time.monotonic()

        OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
        name = f"{datetime.now():%Y%m%d-%H%M%S}-{tag}.wav"
        path = OUTPUT_DIR / name
        audio = np.concatenate([silence(FILE_PAD_START_S, sr), audio, silence(FILE_PAD_END_S, sr)])
        write_audio(str(path), audio, sr)
        self._prune_outputs()
        duration = len(audio) / sr if sr else 0.0
        return {
            "file": str(path),
            "name": name,
            "duration_s": round(duration, 2),
            "generation_s": round(gen_s, 2),
            "first_audio_s": round(first_audio or 0.0, 2),
            "realtime_x": round(duration / gen_s, 2) if gen_s else None,
            "played": play,
        }

    def _source(self, model_id, text, ref_audio, ref_text, reference_id, language, temperature, top_p, top_k, speed, seed):
        prof = profile(model_id)
        if is_cloud(model_id):
            api_speed = min(max(speed, 0.5), 2.0)
            source = cloud.synthesize(
                MODELS[model_id]["api_model"],
                prof.prepare(text),
                reference_id=reference_id,
                ref_audio=Path(ref_audio).read_bytes() if ref_audio and not reference_id else None,
                ref_text=ref_text,
                temperature=temperature if "temperature" in prof.params else None,
                top_p=top_p if "top_p" in prof.params else None,
                speed=api_speed,
                language=language,
            )
            return source, cloud.SAMPLE_RATE, speed / api_speed
        model = self.tts(model_id)
        if seed is not None:
            mx.random.seed(seed)
        results = model.generate(text=prof.prepare(text), **prof.kwargs(model, ref_audio, ref_text, temperature, top_p, top_k))
        return (np.asarray(r.audio, dtype=np.float32).reshape(-1) for r in results), model.sample_rate, speed

    def _generate(self, model_id, text, ref_audio, ref_text, reference_id, language, temperature, top_p, top_k, speed, seed, play, epoch):
        source, sr, speed = self._source(model_id, text, ref_audio, ref_text, reference_id, language, temperature, top_p, top_k, speed, seed)
        stream_play = play and abs(speed - 1.0) < 1e-3
        if play and not self.speaker.begin(sr, streaming=stream_play):
            play = stream_play = False
        try:
            chunks: list[np.ndarray] = []
            t0 = time.perf_counter()
            first_audio = None
            for a in source:
                if self._epoch != epoch:
                    raise Cancelled()
                if first_audio is None:
                    first_audio = time.perf_counter() - t0
                chunks.append(a)
                if stream_play:
                    self.speaker.queue(a)
            gen_s = time.perf_counter() - t0
            audio = np.concatenate(chunks) if chunks else np.zeros(0, np.float32)
            audio = time_stretch(audio, speed)
            if play:
                if not stream_play:
                    self.speaker.queue(audio)
                self.speaker.finish()
                log.info("playback: %d rebuffers, %d device underflows so far", self.speaker.underruns, self.speaker.dropouts)
        except Cancelled:
            raise
        except BaseException:
            if play:
                self.speaker.flush()
            raise
        return audio, sr, gen_s, first_audio, play

    def transcribe(self, path: str, language: str | None) -> dict:
        with self._gen_lock:
            self.busy = True
            try:
                return self._on_mlx(self._transcribe, path, language)
            finally:
                self.busy = False
                self._last_used = time.monotonic()

    def _transcribe(self, path: str, language: str | None) -> dict:
        model = self.stt()
        t = time.perf_counter()
        out = model.generate(path, language=language)
        return {
            "text": (out.text or "").strip(),
            "language": getattr(out, "language", None) or language,
            "seconds": round(time.perf_counter() - t, 2),
        }

    @staticmethod
    def _prune_outputs() -> None:
        files = sorted(OUTPUT_DIR.glob("*.wav"), key=lambda p: p.stat().st_mtime)
        for p in files[:-MAX_OUTPUT_FILES]:
            p.unlink(missing_ok=True)


class History:
    def __init__(self, size: int = 200) -> None:
        self._lock = threading.Lock()
        self._items: deque[dict] = deque(maxlen=size)
        if HISTORY_FILE.exists():
            for line in HISTORY_FILE.read_text().splitlines()[-size:]:
                try:
                    self._items.append(json.loads(line))
                except json.JSONDecodeError:
                    continue

    def add(self, item: dict) -> None:
        with self._lock:
            self._items.append(item)
            HISTORY_FILE.parent.mkdir(parents=True, exist_ok=True)
            with HISTORY_FILE.open("a") as f:
                f.write(json.dumps(item, ensure_ascii=False) + "\n")

    def recent(self, n: int = 50) -> list[dict]:
        with self._lock:
            items = list(self._items)[-n:]
        return [i for i in reversed(items) if (OUTPUT_DIR / i.get("name", "")).is_file()]

    def last(self) -> dict | None:
        r = self.recent(1)
        return r[0] if r else None


class Activity:
    def __init__(self, size: int = 200) -> None:
        self._items: deque[dict] = deque(maxlen=size)
        self._lock = threading.Lock()

    def add(self, tool: str, ms: float, ok: bool, detail: str = "") -> None:
        with self._lock:
            self._items.append(
                {"ts": datetime.now().isoformat(timespec="seconds"), "tool": tool, "ms": round(ms), "ok": ok, "detail": detail[:300]}
            )

    def recent(self, n: int = 100) -> list[dict]:
        with self._lock:
            return list(reversed(list(self._items)[-n:]))


engine = Engine()
history = History()
activity = Activity()
