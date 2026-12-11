"""Pull the most liked public Fish Audio voices (metadata, sample clip, transcript, cover) for local use.

Keeps the top N voices per configured language by likes, skips re-uploads (same title, same sample
transcript, or a speaker voiceprint too close to a more liked voice) and voices whose sample is
in another language, and deletes everything else from the local library except pinned and default voices.

    python -m voiceover.pull_voices                     # languages and count from settings
    python -m voiceover.pull_voices --lang de --top 300
    python -m voiceover.pull_voices --offline           # re-select from what is already downloaded
    python -m voiceover.pull_voices --add https://fish.audio/m/<id>   # keep a specific voice too
"""

import argparse
import json
import re
import shutil
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import httpx
import numpy as np

from .config import LANGUAGE_NAMES, VERSION, VOICE_INDEX, VOICES_DIR
from .textprep import sounds_like
from .voices import load_settings

PINNED_FILE = VOICES_DIR / "pinned.json"

API = "https://api.fish.audio/model"
COVER_BASE = "https://public-platform.r2.fish.audio/"
PAGE_SIZE = 100
MAX_PAGES = 10
USER_AGENT = f"voiceover-local/{VERSION}"
ID_RE = re.compile(r"[0-9a-f]{32}")
NON_WORD_RE = re.compile(r"[\W_]+")
SAME_SPEAKER = 0.82
BATCH = 64


def fetch_page(client: httpx.Client, lang: str, page: int, sort: str = "task_count", tag: str | None = None) -> list[dict]:
    params = {"page_size": PAGE_SIZE, "page_number": page, "language": lang, "sort_by": sort}
    if tag:
        params["tag"] = tag
    for attempt in range(4):
        r = client.get(API, params=params)
        if r.status_code == 429 or r.status_code >= 500:
            time.sleep(2**attempt)
            continue
        r.raise_for_status()
        return r.json().get("items", [])
    r.raise_for_status()
    return []


def usable(item: dict, lang: str) -> bool:
    return (
        bool(ID_RE.fullmatch(str(item.get("_id", ""))))
        and item.get("type") == "tts"
        and item.get("state") == "trained"
        and item.get("visibility") == "public"
        and not item.get("dmca_taken_down")
        and lang in (item.get("languages") or [])
        and any(s.get("audio") and (s.get("text") or "").strip() for s in item.get("samples") or [])
    )


def to_record(item: dict, lang: str) -> dict:
    sample = next(s for s in item["samples"] if s.get("audio") and (s.get("text") or "").strip())
    return {
        "id": item["_id"],
        "title": item.get("title") or "",
        "description": item.get("description") or "",
        "tags": item.get("tags") or [],
        "languages": item.get("languages") or [lang],
        "language": lang,
        "author": (item.get("author") or {}).get("nickname") or "",
        "likes": item.get("like_count") or 0,
        "uses": item.get("task_count") or 0,
        "ref_text": sample["text"].strip(),
        "sample_url": sample["audio"],
        "cover_url": COVER_BASE + item["cover_image"] if item.get("cover_image") else None,
        "source": "fish.audio",
    }


def download(client: httpx.Client, url: str, dest: Path) -> bool:
    if dest.exists() and dest.stat().st_size > 0:
        return True
    try:
        r = client.get(url, follow_redirects=True)
        r.raise_for_status()
    except httpx.HTTPError:
        return False
    tmp = dest.with_suffix(dest.suffix + ".part")
    tmp.write_bytes(r.content)
    tmp.replace(dest)
    return True


def fetch_assets(client: httpx.Client, rec: dict) -> dict | None:
    d = VOICES_DIR / rec["id"]
    d.mkdir(parents=True, exist_ok=True)
    if not download(client, rec["sample_url"], d / "ref.mp3"):
        return None
    rec["ref_audio"] = f"{rec['id']}/ref.mp3"
    if rec["cover_url"] and download(client, rec["cover_url"], d / "cover.webp"):
        rec["cover"] = f"{rec['id']}/cover.webp"
    return rec


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def dedupe_keys(rec: dict) -> list[str]:
    keys = []
    title = NON_WORD_RE.sub("", rec.get("title", "").lower())
    if title:
        keys.append("t:" + title)
    text = NON_WORD_RE.sub("", rec.get("ref_text", "").lower())
    if text:
        keys.append("x:" + text)
    return keys


class Voiceprints:
    def __init__(self, client: httpx.Client | None, workers: int) -> None:
        self.client = client
        self.workers = workers
        self._model = None

    def prefetch(self, recs: list[dict]) -> None:
        todo = [r for r in recs if not (VOICES_DIR / r["id"] / "ref.mp3").exists()]
        if todo and self.client is not None:
            with ThreadPoolExecutor(self.workers) as pool:
                list(pool.map(lambda r: fetch_assets(self.client, r), todo))

    def get(self, rec: dict) -> np.ndarray | None:
        d = VOICES_DIR / rec["id"]
        cached = d / "voiceprint.npy"
        if cached.exists():
            return np.load(cached)
        ref = d / "ref.mp3"
        if not ref.exists():
            return None
        from mlx_audio.audio_io import read
        from scipy.signal import resample_poly

        try:
            audio, sr = read(str(ref))
        except Exception:
            return None
        if audio.ndim > 1:
            audio = audio.mean(axis=int(np.argmin(audio.shape)))
        audio = resample_poly(audio, 16000, sr).astype(np.float32)[: 16000 * 20]
        if len(audio) < 16000:
            return None
        if self._model is None:
            from mlx_audio.codec.models.ecapa_tdnn import EcapaSpeakerEmbeddingExtractor

            self._model = EcapaSpeakerEmbeddingExtractor.from_pretrained()
        vec = np.array(self._model.encode(audio), dtype=np.float32)
        np.save(cached, vec)
        return vec


def progress(done: int, total: int) -> None:
    print(f"@progress {done} {total}", flush=True)


def select_top(candidates: list[dict], langs: list[str], top: int, prints: Voiceprints) -> list[dict]:
    seen_ids: set[str] = set()
    seen_keys: set[str] = set()
    chosen: list[dict] = []
    vecs: list[np.ndarray] = []
    skipped = 0
    for lang in langs:
        n = 0
        pool = [
            r
            for r in sorted(candidates, key=lambda r: -(r.get("likes") or 0))
            if (r.get("language") == lang or lang in (r.get("languages") or []))
            and sounds_like(r.get("ref_text", ""), lang)
        ]
        log(f"{lang}: {len(pool)} candidates with a {LANGUAGE_NAMES[lang]} sample")
        for start in range(0, len(pool), BATCH):
            if n >= top:
                break
            batch = [r for r in pool[start : start + BATCH] if r["id"] not in seen_ids and not seen_keys.intersection(dedupe_keys(r))]
            prints.prefetch(batch)
            for rec in batch:
                if n >= top:
                    break
                keys = dedupe_keys(rec)
                if rec["id"] in seen_ids or seen_keys.intersection(keys):
                    continue
                vec = prints.get(rec)
                if vec is None:
                    continue
                if vecs:
                    sims = np.stack(vecs) @ vec
                    best = int(sims.argmax())
                    if sims[best] >= SAME_SPEAKER:
                        skipped += 1
                        log(f"  same voice as {chosen[best]['title']!r} ({sims[best]:.2f}): skip {rec['title']!r}")
                        continue
                seen_ids.add(rec["id"])
                seen_keys.update(keys)
                chosen.append({**rec, "language": lang})
                vecs.append(vec)
                n += 1
                progress(len(chosen), top * len(langs))
    log(f"skipped {skipped} re-uploads of the same voice")
    return chosen


def write_index(records: list[dict]) -> None:
    tmp = VOICE_INDEX.with_suffix(".json.part")
    tmp.write_text(json.dumps(records, ensure_ascii=False, indent=1))
    tmp.replace(VOICE_INDEX)


def prune(keep: set[str]) -> int:
    removed = 0
    for d in VOICES_DIR.iterdir():
        if d.is_dir() and ID_RE.fullmatch(d.name) and d.name not in keep:
            shutil.rmtree(d)
            removed += 1
    return removed


def list_candidates(client: httpx.Client, lang: str, tags: int, workers: int) -> list[dict]:
    def run(queries: list[tuple[str, str | None]]) -> list[dict]:
        def one(q: tuple[str, str | None]) -> list[dict]:
            sort, tag = q
            out = []
            for page in range(1, MAX_PAGES + 1):
                try:
                    items = fetch_page(client, lang, page, sort, tag)
                except httpx.HTTPError:
                    break
                out += items
                if len(items) < PAGE_SIZE:
                    break
            return out

        with ThreadPoolExecutor(workers) as pool:
            return [i for items in pool.map(one, queries) for i in items]

    items = run([("task_count", None), ("score", None)])
    counts: dict[str, int] = {}
    for i in items:
        for t in i.get("tags") or []:
            counts[t] = counts.get(t, 0) + 1
    top_tags = [t for t, _ in sorted(counts.items(), key=lambda kv: -kv[1])[:tags]]
    items += run([("task_count", t) for t in top_tags])
    found = {i["_id"]: i for i in items if usable(i, lang)}
    return [to_record(i, lang) for i in found.values()]


def load_pinned() -> list[str]:
    return json.loads(PINNED_FILE.read_text()) if PINNED_FILE.exists() else []


def fetch_voice(client: httpx.Client, voice_id: str) -> dict | None:
    r = client.get(f"{API}/{voice_id}")
    if r.status_code == 404:
        return None
    r.raise_for_status()
    item = r.json()
    langs = item.get("languages") or []
    lang = next((l for l in langs if l in LANGUAGE_NAMES), langs[0] if langs else None)
    return to_record(item, lang) if lang and usable(item, lang) else None


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--lang", action="append", choices=sorted(LANGUAGE_NAMES), help="Language(s), default from settings")
    parser.add_argument("--top", type=int, help="Voices to keep per language, default from settings")
    parser.add_argument("--tags", type=int, default=30, help="Also list the top voices of this many popular tags")
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument("--offline", action="store_true", help="Only re-select from voices already downloaded")
    parser.add_argument("--add", action="append", default=[], help="Voice id or fish.audio URL to keep regardless of rank")
    args = parser.parse_args()
    settings = load_settings()
    langs = args.lang or settings["library_languages"]
    top = args.top or int(settings["voices_per_language"])

    VOICES_DIR.mkdir(parents=True, exist_ok=True)
    existing = {v["id"]: v for v in json.loads(VOICE_INDEX.read_text())} if VOICE_INDEX.exists() else {}
    candidates = dict(existing)

    with httpx.Client(timeout=60, headers={"User-Agent": USER_AGENT}) as client:
        if not args.offline:
            for lang in langs:
                log(f"@phase listing {LANGUAGE_NAMES[lang]} voices")
                listed = list_candidates(client, lang, args.tags, args.workers)
                for rec in listed:
                    candidates[rec["id"]] = {**existing.get(rec["id"], {}), **rec}
                log(f"{lang}: listed {len(listed)} usable voices")

        pinned = load_pinned()
        for ref in args.add:
            m = ID_RE.search(ref)
            if not m:
                sys.exit(f"no voice id in {ref!r}")
            rec = candidates.get(m[0]) or fetch_voice(client, m[0])
            if rec is None:
                sys.exit(f"voice {m[0]} not found or not public")
            candidates[rec["id"]] = rec
            if rec["id"] not in pinned:
                pinned.append(rec["id"])
            log(f"pinned {rec['title']} ({rec['language']}, {rec['uses']} uses)")
        if args.add:
            PINNED_FILE.write_text(json.dumps(pinned, indent=1))

        log("@phase picking voices")
        chosen = select_top(list(candidates.values()), langs, top, Voiceprints(None if args.offline else client, args.workers))
        ids = {r["id"] for r in chosen}
        defaults = {v for v in (settings.get("default_voice") or {}).values() if v}
        chosen += [candidates[i] for i in dict.fromkeys(pinned + sorted(defaults)) if i not in ids and i in candidates]

        missing = [r for r in chosen if not (VOICES_DIR / r["id"] / "ref.mp3").exists()]
        if args.offline:
            chosen = [r for r in chosen if r not in missing or r["id"] in pinned]
            missing = [r for r in missing if r["id"] in pinned]
        if missing:
            log(f"@phase downloading {len(missing)} samples")
            t0 = time.time()
            with ThreadPoolExecutor(args.workers) as pool:
                fetched = {r["id"]: r for r in pool.map(lambda r: fetch_assets(client, r), missing) if r}
            chosen = [fetched.get(r["id"], r) for r in chosen if r["id"] in fetched or r not in missing]
            log(f"downloaded {len(fetched)} in {time.time() - t0:.0f}s")

    write_index(chosen)
    removed = prune({r["id"] for r in chosen})
    by_lang = {lang: sum(1 for r in chosen if r["language"] == lang) for lang in langs}
    log(f"done: kept {len(chosen)} voices {by_lang}, removed {removed} folders")


if __name__ == "__main__":
    main()
