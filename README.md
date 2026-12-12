# Voiceover

Voice-over on Apple Silicon Macs: Fish Audio TTS (Drama 3 or S2 Pro running locally, or Fish Audio cloud models including the free ones) and local Whisper large-v3-turbo STT, served as a streamable-HTTP MCP server for any MCP client, with a native macOS app.

## Install (users)

One line in Terminal, no security prompts (downloads the DMG, checks its sha256, installs to Applications and opens it):

```bash
curl -fsSL https://github.com/litvinovvo/voiceover/releases/latest/download/install.sh | bash
```

Or download the DMG from [Releases](https://github.com/litvinovvo/voiceover/releases/latest) in a browser and drag Voiceover to Applications. The app is self-signed rather than notarized by Apple, so the first launch is blocked once: open System Settings → Privacy & Security, click "Open Anyway" next to Voiceover, and confirm.

Then the setup wizard checks the Mac, recommends a model for its memory, asks which languages you voice over in (each gets detection, a default voice and params) and which languages to pull sample voices for (any voice can speak any language), downloads the model and the voice library, and connects your agents (Claude Code and Codex with one click, copyable configs for others).

Nothing else to install: Python and all packages ship inside the app. Requires macOS 14+ on Apple Silicon.

| Model | Download | Memory | For Macs with |
|---|---|---|---|
| Drama 3 · 8-bit | 42 GB | ~44 GB | 64 GB+ |
| Drama 3 · 4-bit | 24 GB | ~22 GB | 36 GB+ |
| Drama 3 · 3-bit | 20 GB | ~19 GB | 32 GB+ |
| S2 Pro · full precision | 11 GB | ~12 GB | 24 GB+ |
| S2 Pro · 8-bit | 6.7 GB | ~8–10 GB | 16 GB+ |

### Fish Audio cloud

Instead of a local model you can use Fish Audio's API with your own key (create one at [fish.audio/app/api-keys](https://fish.audio/app/api-keys/), paste it in the setup wizard or Settings → Speech model). Nothing to download, works on any Mac, needs internet; the text you voice over is sent to Fish Audio.

| Model | Price (per 1M bytes of text) | Sampling |
|---|---|---|
| S3 Pro Free | free, under fair-use limits | managed by Fish Audio; speed only |
| S2.1 Pro Free | free | temperature, top-p, speed; point tags only |
| S3 Pro | $15 | managed by Fish Audio; speed only |
| Drama 3 | $50 | temperature, top-p, speed |
| S2.1 Pro | $15 | temperature, top-p, speed; point tags only |

Library voices are sent as their Fish Audio voice IDs; your own cloned voices are sent as the reference clip with each request. Seed and top-k only apply to local models. The key is stored in `~/Library/Application Support/Voiceover/data/fish_api_key` (readable only by your user) or taken from the `FISH_API_KEY` environment variable of the server. A key without the `billing:read` scope works but can't show the credit balance.

Models live in the Hugging Face cache (`~/.cache/huggingface/hub`). App data (settings, voices, generated audio, logs) lives in `~/Library/Application Support/Voiceover`. Settings → Uninstall removes all of it.

## Pieces

| Part | Where |
|---|---|
| MCP server + admin API | `voiceover/server.py`, `http://127.0.0.1:8787/mcp` |
| Engine (lazy load, streaming playback in a separate audio process, queue, idle unload after 20 min) | `voiceover/engine.py`, `voiceover/player.py` |
| Fish Audio cloud client (streamed PCM, retries, key storage) | `voiceover/cloud.py` |
| Model catalog and per-model profiles, downloads | `voiceover/catalog.json`, `voiceover/models.py` |
| Text prep guide (per model) + cleaner + language detection | `voiceover/textprep.py` |
| Voice library (most liked Fish Audio voices per library language) | `voiceover/pull_voices.py` |
| Native app (SwiftUI, menu bar + window, setup wizard) | `app/Sources` |
| Background service ("Voiceover Server") | `Contents/Library/LaunchAgents/local.voiceover.mcp.plist` inside the app, registered by the app; shown under Voiceover in System Settings → Login Items & Extensions |

## MCP tools

`speak`, `stop`, `replay`, `tts_guide`, `clean_text`, `list_voices`, `get_voice`, `voice_tags`, `set_default_voice`, `transcribe`, `add_voice`, `status`. Prompt: `voice_over`.

```bash
claude mcp add --transport http --scope user voiceover http://127.0.0.1:8787/mcp   # Claude Code
codex mcp add voiceover --url http://127.0.0.1:8787/mcp                            # Codex CLI
```

Cursor / other JSON configs: `{"mcpServers": {"voiceover": {"url": "http://127.0.0.1:8787/mcp"}}}`. Stdio-only clients: `npx -y mcp-remote http://127.0.0.1:8787/mcp`.

## Build (developers)

Needs Xcode Command Line Tools and [uv](https://docs.astral.sh/uv/). Dependencies are pinned with hashes in `requirements.lock`; the build installs them with `--require-hashes` into an embedded CPython inside the app. Package indexes come from your uv config (PyPI by default). `uv sync` creates a local `uv.lock` (not committed, since it records your index URLs); while it exists, the build re-exports `requirements.lock` from it, so run `uv lock` after changing dependencies in `pyproject.toml`.

```bash
uv sync                      # dev environment
uv run python -m voiceover.server
app/build.sh --install       # self-contained Voiceover.app into ~/Applications
app/package.sh               # build/Voiceover-<version>.dmg
```

Builds are signed with a self-signed identity that `app/signing.sh` creates once in `~/.config/voiceover-signing` (back it up: a stable identity keeps the login item and macOS permissions across updates). `package.sh` also writes `build/install.sh`, pinned to the DMG's sha256; set `RELEASE_URL` to where you upload the DMG:

```bash
RELEASE_URL=https://github.com/<you>/voiceover/releases/download/vX.Y.Z/Voiceover-X.Y.Z.dmg app/package.sh
```

With an Apple Developer ID the DMG opens with no prompts at all, even from a browser:

```bash
SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=voiceover app/package.sh
```

Licences: model weights come under Fish Audio's own licenses (check each model card before commercial use). Library voices are community uploads on fish.audio, and some imitate real people.
