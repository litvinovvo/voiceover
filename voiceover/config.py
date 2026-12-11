import json
import os
from pathlib import Path

HOME = Path(os.environ.get("VOICEOVER_HOME") or Path.home() / "Library/Application Support/Voiceover")
DATA_DIR = HOME / "data"
VOICES_DIR = DATA_DIR / "voices"
CUSTOM_VOICES_DIR = DATA_DIR / "custom_voices"
VOICE_INDEX = VOICES_DIR / "index.json"
SETTINGS_FILE = DATA_DIR / "settings.json"
OUTPUT_DIR = HOME / "output"
HISTORY_FILE = OUTPUT_DIR / "history.jsonl"
LOG_FILE = HOME / "logs" / "server.log"
LAUNCHD_LABEL = "local.voiceover.mcp"
VERSION = "0.2.0"


def _bundle_build() -> str:
    import plistlib
    import sys

    info = Path(sys.executable).resolve().parents[3] / "Info.plist"
    try:
        return str(plistlib.loads(info.read_bytes()).get("CFBundleVersion", "dev"))
    except (OSError, ValueError, IndexError):
        return "dev"


BUILD = _bundle_build()

HOST = "127.0.0.1"
PORT = 8787

CATALOG = json.loads((Path(__file__).with_name("catalog.json")).read_text())
MODELS = {m["id"]: m for m in CATALOG["models"]}
EXTRAS = {m["id"]: m for m in CATALOG["extras"]}
LANGUAGE_NAMES: dict[str, str] = CATALOG["languages"]

STT_MODEL = EXTRAS["whisper"]["repo"]
DENOISE_MODEL = EXTRAS["denoise"]["repo"]
VOICEPRINT_MODEL = EXTRAS["voiceprint"]["repo"]

IDLE_UNLOAD_SECONDS = 20 * 60
MAX_OUTPUT_FILES = 300

PLAY_LEAD_IN_S = 0.5
PLAY_TAIL_S = 0.6
FILE_PAD_START_S = 0.25
FILE_PAD_END_S = 0.3


def ram_gb() -> float:
    return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30


def recommended_model(ram: float | None = None) -> str:
    ram = ram_gb() if ram is None else ram
    fits = [m for m in CATALOG["models"] if m["min_ram_gb"] <= ram + 0.5]
    return (fits[0] if fits else CATALOG["models"][-1])["id"]
