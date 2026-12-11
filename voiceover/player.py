"""Gapless audio output.

Keeps one output stream open across chunks and takes and feeds silence when there is
nothing to play. Opening and closing the stream per chunk (as mlx_audio's AudioPlayer does on
every buffer underrun) makes Bluetooth headphones re-wake and swallow the first and last
fraction of a second.
"""

import logging
import threading
import time
from collections import deque

import numpy as np
import sounddevice as sd

log = logging.getLogger("voiceover.player")


class Speaker:
    def __init__(self, lead_in_s: float, tail_s: float, prebuffer_s: float = 1.0, rebuffer_s: float = 0.5, idle_close_s: float = 30.0) -> None:
        self.lead_in_s = lead_in_s
        self.tail_s = tail_s
        self.prebuffer_s = prebuffer_s
        self.rebuffer_s = rebuffer_s
        self.idle_close_s = idle_close_s
        self.gap_s = 0.4
        self._lock = threading.Lock()
        self._stream_lock = threading.Lock()
        self._buf: deque[np.ndarray] = deque()
        self._buffered = 0
        self._stream: sd.OutputStream | None = None
        self._sr = 0
        self._hold_until = 0
        self._generating = False
        self._last_output = time.monotonic()
        self.underruns = 0
        self.dropouts = 0
        threading.Thread(target=self._idle_watch, daemon=True).start()

    @property
    def playing(self) -> bool:
        with self._lock:
            return self._buffered > 0

    def begin(self, sr: int, streaming: bool, interrupt: bool = False) -> bool:
        if interrupt or (self._sr and sr != self._sr):
            self.flush()
        with self._stream_lock:
            try:
                fresh = self._ensure_stream(sr)
            except sd.PortAudioError:
                log.exception("no audio output; generating without playback")
                return False
            self._last_output = time.monotonic()
        with self._lock:
            queued = self._buffered > 0
            self._push(np.zeros(int((self.lead_in_s if fresh else self.gap_s) * sr), np.float32))
            self._generating = streaming
            self._hold_until = self._buffered + int(self.prebuffer_s * sr) if streaming and not queued else 0
            self.underruns = 0
            self.dropouts = 0
        return True

    def queue(self, samples: np.ndarray) -> None:
        with self._lock:
            self._push(np.asarray(samples, np.float32).reshape(-1))
            if self._hold_until and self._buffered >= self._hold_until:
                self._hold_until = 0

    def finish(self) -> None:
        with self._lock:
            self._push(np.zeros(int(self.tail_s * self._sr), np.float32))
            self._generating = False
            self._hold_until = 0

    def flush(self) -> bool:
        with self._lock:
            had = self._buffered > 0
            self._clear()
            return had

    def _clear(self) -> None:
        self._buf.clear()
        self._buffered = 0
        self._hold_until = 0
        self._generating = False

    def _push(self, a: np.ndarray) -> None:
        if len(a):
            self._buf.append(a)
            self._buffered += len(a)

    def _ensure_stream(self, sr: int) -> bool:
        if self._stream is not None and self._sr == sr and self._stream.active:
            return False
        self._close_stream()
        sd._terminate()
        sd._initialize()
        self._sr = sr
        self._stream = sd.OutputStream(samplerate=sr, channels=1, dtype="float32", latency="high", callback=self._callback)
        self._stream.start()
        log.info("audio stream opened (%d Hz, %s)", sr, sd.query_devices(kind="output")["name"])
        return True

    def _close_stream(self) -> None:
        stream, self._stream = self._stream, None
        if stream is None:
            return
        try:
            stream.abort()
            stream.close()
        except sd.PortAudioError:
            log.exception("closing audio stream")
        log.info("audio stream closed")

    def _callback(self, outdata, frames, _time, status) -> None:
        if status.output_underflow:
            self.dropouts += 1
        out = outdata[:, 0]
        out.fill(0)
        with self._lock:
            if self._hold_until or not self._buf:
                return
            filled = 0
            while filled < frames and self._buf:
                head = self._buf[0]
                n = min(frames - filled, len(head))
                out[filled : filled + n] = head[:n]
                filled += n
                if n == len(head):
                    self._buf.popleft()
                else:
                    self._buf[0] = head[n:]
            self._buffered -= filled
            self._last_output = time.monotonic()
            if not self._buf and self._generating:
                self.underruns += 1
                self._hold_until = int(self.rebuffer_s * self._sr)

    def _idle_watch(self) -> None:
        while True:
            time.sleep(5)
            with self._stream_lock:
                with self._lock:
                    idle = self._stream is not None and not self._buf and time.monotonic() - self._last_output > self.idle_close_s
                if idle:
                    self._close_stream()
