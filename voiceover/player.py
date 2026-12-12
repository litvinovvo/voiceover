"""Gapless audio output in a child process.

Keeps one output stream open across chunks and takes and feeds silence when there is
nothing to play. Opening and closing the stream per chunk (as mlx_audio's AudioPlayer does on
every buffer underrun) makes Bluetooth headphones re-wake and swallow the first and last
fraction of a second.

The stream callback runs in its own process: in the server process, model generation holds
the GIL for tens of milliseconds at a time, the real-time audio thread misses its deadline
and the output clicks, while the saved file stays clean.
"""

import logging
import os
import struct
import subprocess
import sys
import threading
import time
from collections import deque

import numpy as np

log = logging.getLogger("voiceover.player")


class _Output:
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
        self._stream = None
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
                log.exception("no audio output")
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


HEADER = struct.Struct("<cI")
BEGIN = struct.Struct("<I??")
STATS = struct.Struct("<II")


def _read(stream, n: int) -> bytes:
    data = b""
    while len(data) < n:
        part = stream.read(n - len(data))
        if not part:
            raise EOFError
        data += part
    return data


def _serve(lead_in_s: float, tail_s: float) -> None:
    global sd
    import sounddevice as sd

    out = _Output(lead_in_s, tail_s)
    rd, wr = sys.stdin.buffer, sys.stdout.buffer
    while True:
        try:
            op, size = HEADER.unpack(_read(rd, HEADER.size))
            payload = _read(rd, size)
        except EOFError:
            return
        if op == b"q":
            out.queue(np.frombuffer(payload, np.float32))
            continue
        if op == b"b":
            reply = bytes([out.begin(*BEGIN.unpack(payload))])
        elif op == b"f":
            out.finish()
            continue
        elif op == b"x":
            reply = bytes([out.flush()])
        elif op == b"p":
            reply = bytes([out.playing])
        elif op == b"s":
            reply = STATS.pack(out.underruns, out.dropouts)
        else:
            continue
        wr.write(reply)
        wr.flush()


class Speaker:
    """Talks to the audio process over its stdin/stdout; begin() starts it again if it exited."""

    def __init__(self, lead_in_s: float, tail_s: float) -> None:
        self._args = [str(lead_in_s), str(tail_s)]
        self._lock = threading.Lock()
        self._proc: subprocess.Popen | None = None

    def _call(self, op: bytes, payload: bytes = b"", reply: int = 0) -> bytes | None:
        with self._lock:
            if self._proc is not None and self._proc.poll() is not None:
                log.warning("audio process exited with code %s", self._proc.returncode)
                self._proc = None
            if self._proc is None:
                if op != b"b":
                    return None
                self._proc = subprocess.Popen(
                    [sys.executable, "-s", "-m", "voiceover.player", *self._args],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                )
            try:
                self._proc.stdin.write(HEADER.pack(op, len(payload)) + payload)
                self._proc.stdin.flush()
                return _read(self._proc.stdout, reply) if reply else b""
            except (OSError, EOFError):
                log.warning("lost the audio process")
                self._proc.kill()
                self._proc = None
                return None

    def begin(self, sr: int, streaming: bool, interrupt: bool = False) -> bool:
        r = self._call(b"b", BEGIN.pack(sr, streaming, interrupt), 1)
        return bool(r and r[0])

    def queue(self, samples: np.ndarray) -> None:
        self._call(b"q", np.ascontiguousarray(samples, np.float32).reshape(-1).tobytes())

    def finish(self) -> None:
        self._call(b"f")

    def flush(self) -> bool:
        r = self._call(b"x", reply=1)
        return bool(r and r[0])

    @property
    def playing(self) -> bool:
        r = self._call(b"p", reply=1)
        return bool(r and r[0])

    def _stats(self) -> tuple[int, int]:
        r = self._call(b"s", reply=STATS.size)
        return STATS.unpack(r) if r else (0, 0)

    @property
    def underruns(self) -> int:
        return self._stats()[0]

    @property
    def dropouts(self) -> int:
        return self._stats()[1]


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, stream=sys.stderr, format="%(asctime)s %(levelname)s %(name)s %(message)s")
    _serve(float(sys.argv[1]), float(sys.argv[2]))
