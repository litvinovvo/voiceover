"""Fish Audio model catalog, per-family generation profiles, and downloads.

    python -m voiceover.models download <model-id|extra-id>   # prints "@progress <done> <total>" lines
    python -m voiceover.models delete <model-id>
"""

import json
import os
import re
import shutil
import sys
import threading
from pathlib import Path

from .config import DATA_DIR, EXTRAS, MODELS

INSTALLED_FILE = DATA_DIR / "models.json"

PAIRED_RE = re.compile(r"<(whisper|emphasis|stress|soft|forceful|slow|fast)>(.*?)</\1>", re.S)
LANG_TAG_RE = re.compile(r"</?(?:english|russian|french|spanish|german|japanese|chinese|korean|italian)>")


class Profile:
    family = ""
    title = ""
    defaults = {"temperature": 1.0, "top_p": 0.9, "top_k": None}
    paired_tags = True

    def prepare(self, text: str) -> str:
        return text

    def kwargs(self, model, ref_audio: str | None, ref_text: str | None, temperature, top_p, top_k) -> dict:
        raise NotImplementedError


class Drama3(Profile):
    family = "drama3"
    title = "Fish Audio Drama 3"
    defaults = {"temperature": 1.0, "top_p": 0.9, "top_k": None}

    def kwargs(self, model, ref_audio, ref_text, temperature, top_p, top_k) -> dict:
        return {
            "ref_audio": ref_audio,
            "ref_text": ref_text,
            "temperature": temperature,
            "top_p": top_p,
            "top_k": top_k,
            "stream": True,
            "first_chunk_frames": 4,
        }


class S2Pro(Profile):
    family = "s2pro"
    title = "Fish Audio S2 Pro"
    defaults = {"temperature": 0.7, "top_p": 0.7, "top_k": 30}
    paired_tags = False

    def __init__(self) -> None:
        self._ref: tuple | None = None

    def prepare(self, text: str) -> str:
        text = PAIRED_RE.sub(lambda m: f"[{m.group(1)}] {m.group(2)}", text)
        return LANG_TAG_RE.sub("", text)

    def _ref_audio(self, path: str, sr: int):
        from mlx_audio.utils import load_audio

        key = (path, Path(path).stat().st_mtime, sr)
        if self._ref is None or self._ref[0] != key:
            self._ref = (key, load_audio(path, sample_rate=sr))
        return self._ref[1]

    def kwargs(self, model, ref_audio, ref_text, temperature, top_p, top_k) -> dict:
        return {
            "ref_audio": self._ref_audio(ref_audio, model.sample_rate) if ref_audio else None,
            "ref_text": ref_text,
            "temperature": temperature,
            "top_p": top_p,
            "top_k": self.defaults["top_k"] if top_k is None else top_k,
            "stream": True,
            "streaming_interval": 0.5,
            "verbose": False,
        }


PROFILES: dict[str, Profile] = {"drama3": Drama3(), "s2pro": S2Pro()}


def profile(model_id: str) -> Profile:
    return PROFILES[MODELS[model_id]["family"]]


def _repo(item_id: str) -> str:
    entry = MODELS.get(item_id) or EXTRAS.get(item_id)
    if entry is None:
        raise ValueError(f"unknown model {item_id!r}")
    return entry["repo"]


def cache_dir(repo: str) -> Path:
    from huggingface_hub.constants import HF_HUB_CACHE

    return Path(HF_HUB_CACHE) / ("models--" + repo.replace("/", "--"))


def installed() -> list[str]:
    ids = json.loads(INSTALLED_FILE.read_text()) if INSTALLED_FILE.exists() else []
    return [i for i in ids if i in MODELS and cache_dir(MODELS[i]["repo"]).is_dir()]


def _mark(item_id: str, present: bool) -> None:
    ids = [i for i in (json.loads(INSTALLED_FILE.read_text()) if INSTALLED_FILE.exists() else []) if i != item_id]
    if present:
        ids.append(item_id)
    INSTALLED_FILE.parent.mkdir(parents=True, exist_ok=True)
    INSTALLED_FILE.write_text(json.dumps(ids))


def _blob_bytes(repo: str) -> int:
    blobs = cache_dir(repo) / "blobs"
    if not blobs.is_dir():
        return 0
    return sum(p.stat().st_size for p in blobs.iterdir() if p.is_file())


def download(item_id: str) -> None:
    os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
    from huggingface_hub import HfApi, snapshot_download

    repo = _repo(item_id)
    info = HfApi().model_info(repo, files_metadata=True)
    total = sum(s.size or 0 for s in info.siblings)
    start = _blob_bytes(repo)
    done = threading.Event()

    def report() -> None:
        while not done.wait(0.5):
            print(f"@progress {min(_blob_bytes(repo), total)} {total}", flush=True)

    print(f"downloading {repo} ({total / 1e9:.1f} GB, {start / 1e9:.1f} GB already present)", flush=True)
    threading.Thread(target=report, daemon=True).start()
    try:
        snapshot_download(repo)
    finally:
        done.set()
    print(f"@progress {total} {total}", flush=True)
    if item_id in MODELS:
        _mark(item_id, True)
    print(f"downloaded {repo}", flush=True)


def delete(model_id: str) -> None:
    shutil.rmtree(cache_dir(_repo(model_id)), ignore_errors=True)
    _mark(model_id, False)


def main() -> None:
    if len(sys.argv) != 3 or sys.argv[1] not in ("download", "delete"):
        sys.exit(__doc__)
    {"download": download, "delete": delete}[sys.argv[1]](sys.argv[2])


if __name__ == "__main__":
    main()
