# Videofeedback

> Built by **Saasguy** ([@bowtiedsaasguy](https://x.com/bowtiedsaasguy))

A fast, native macOS screen walkthrough recorder built for giving visual and spoken feedback directly to AI coding agents (Claude Code, Codex, Cursor, OpenCode, T3 Code, Antigravity, etc.) — with **zero cloud uploads and zero AI API keys**.

Hit Record, narrate what feels broken or needs changing while clicking through your app, hit Stop, and press `⌘V` directly into your coding agent.

## Highlights

- **Invisible Floating UI**: Always-on-top mini launcher, countdown HUD, recording pill, and confirmation toast all use `sharingType = .none` so they never appear in your recordings or extracted frames.
- **3 Capture Modes**:
  - **Display** — full screen (with multi-display picker).
  - **Window** — interactive hover-to-highlight window picker. By default follows the window's screen region so popups, dropdowns, and sheets on top are captured too; flip **Focus Mode** on to isolate just that window.
  - **Area** — crosshair drag selection with live `W × H` dimensions (`Esc` cancels).
- **Live Mic Level Check + Optional System Audio**: See your voice animate live before recording; system audio is off by default.
- **3-2-1 Countdown + Automatic Focus Restoration**: Configurable `0s` / `3s` / `5s` countdown that restores focus to your target app right before frame 1 begins.
- **Seamless Pause / Resume**: Paused intervals are cleanly stitched out of both the MP4 and the 16 kHz mono narration track (no black gaps or audio drift).
- **Sub-Second Local Stop Pipeline (Zero Export Screen)**:
  - Live in-RAM UI still capture during recording (no post-stop FFmpeg decoding).
  - Parallel frame pruning, 4×3 numbered contact sheets with subtle cursor rings, clean full-resolution stills, and local on-device Speech-to-Text.
  - Automatically copies `clipboard.txt` straight to your clipboard and shows a brief non-blocking toast.
- **Automatic Retention Cleanup**: Sessions older than 14 days (configurable in Settings) are cleaned up automatically on launch and daily.

## Requirements

- macOS 14.0 (Sonoma) or newer (Apple Silicon recommended for CoreML / MLX local transcription)
- Xcode 16+ / Swift 6 toolchain (`swift --version`)

## Build & Install

Build the signed `.app` bundle into `dist/Videofeedback.app`:

```bash
./scripts/build-app.sh
open dist/Videofeedback.app
```

To install into `/Applications`:

```bash
ditto dist/Videofeedback.app /Applications/Videofeedback.app
open /Applications/Videofeedback.app
```

> `./scripts/build-app.sh` builds in release mode (`--debug` for a debug build), assembles `dist/Videofeedback.app`, and applies an ad-hoc code signature (`codesign --force --deep --sign -`, or set `CODESIGN_IDENTITY`) so macOS TCC permissions persist cleanly during local development.

For CLI development & tests:

```bash
swift build
swift test
```

## macOS Permissions

Videofeedback runs as a menu bar utility (`LSUIElement = true`) with no Dock icon clutter. Grant permissions in **System Settings → Privacy & Security** (also accessible right from the app's **Settings** tab):

| Permission | Required? | Purpose |
| --- | --- | --- |
| **Screen Recording** | Required | Captures display/window/area video and live UI stills via ScreenCaptureKit. |
| **Microphone** | Required for narration | Records your voice for local speech-to-text and MP4 audio. |
| **Accessibility** | Optional | Enriches each frame/timeline entry with clicked UI element names/roles and the active browser URL. Global shortcut (`⌥⌘R`) uses Carbon and works *without* Accessibility. |

## Keyboard Shortcuts

- **`⌥⌘R`** (configurable in **Settings**): Global Start / Stop recording toggle (or opens the mini launcher if a window/area or permission still needs to be set).
- **`Esc`**: Cancels Window picker, Area picker, or active countdown.

Menu bar tray (`record.circle`, pulsing red while recording) provides quick access to **Show/Hide Launcher**, **Start/Stop Recording**, **Pause/Resume**, **Copy Last for AI**, **Open Recordings Folder**, **Settings**, and **Quit**.

## Session Output Format

Each recording is saved to `~/Movies/Videofeedback/YYYY-MM-DD_HH-mm-ss/`:

```text
~/Movies/Videofeedback/2026-12-09_14-35-10/
├── recording.mp4          # Hardware-encoded H.264/AAC walkthrough (paused gaps stitched out)
├── frames/                # Clean full-resolution JPEG stills (no overlays or cursor rings)
│   ├── frame_001.jpg
│   └── ...
├── montages/              # 4×3 contact sheets (12 numbered tiles/sheet + timestamps + cursor rings)
│   ├── montage_01.jpg
│   └── ...
├── transcript.txt         # Clean [MM:SS - MM:SS] timestamped speech transcript
├── review.json            # Structured machine-readable timeline, frames, context events, and words
├── report.md              # Scannable Markdown mapping every spoken sentence -> tile #s, app, URL, clicks
└── clipboard.txt          # Compact AI-ready prompt pointing directly to all artifacts above
```

## Local Speech-to-Text Backends

Videofeedback runs 100% locally and automatically falls back if your selected backend isn't installed. Configure your preferred backend in **Settings → Local Speech-to-Text**:

1. **Parakeet CoreML (Default, Fastest)** — Runs NVIDIA `parakeet-tdt-0.6b-v3` on Apple Neural Engine via [FluidAudio](https://github.com/FluidInference/FluidAudio), warm-preloaded at app launch for sub-second Stop latency. Automatically reuses local models in `~/Library/Application Support/FluidAudio/Models/` or `~/Library/Application Support/Spokenly/Models/` if present, otherwise downloads on first use.
2. **MLX Whisper (`large-v3-turbo`)** — Uses local `mlx_whisper` CLI (`pipx install mlx-whisper` / `uv tool install mlx-whisper`) with word timestamps and silence hallucination filtering.
3. **Spokenly CLI** — Uses the local `spokenly` daemon CLI if installed (`~/.local/bin/spokenly` or `/Applications/Spokenly.app/Contents/MacOS/spokenly`).

## Pasting into AI Coding Agents

1. Click **Record** (or press `⌥⌘R`) and talk through the UI issue while clicking/scrolling naturally.
2. Click **Stop** (or press `⌥⌘R`). Within a second, `clipboard.txt` is automatically on your clipboard.
3. Switch to **Claude Code**, **Codex**, **Cursor**, **OpenCode**, **T3 Code**, or **Antigravity** and press **`⌘V`**.

The pasted brief instructs the agent to inspect `report.md` and `montages/montage_01.jpg` first to orient across the entire walkthrough in 1–2 image reads, then zoom in on specific full-resolution `frames/frame_NNN.jpg` stills referenced by tile number for pixel-accurate UI fixes. You can re-copy any past session with 1 click from the **Recordings** tab or **Copy Last for AI** in the menu bar.

### Optional: Install the Agent Skill

This repo ships a ready-to-install agent skill in [`skills/videofeedback/SKILL.md`](skills/videofeedback/SKILL.md) so your coding agents know how to inspect your latest `~/Movies/Videofeedback` sessions automatically:

```bash
# Claude Code
mkdir -p ~/.claude/skills/videofeedback
cp skills/videofeedback/SKILL.md ~/.claude/skills/videofeedback/SKILL.md

# Codex / Cursor / OpenCode / T3 Code
mkdir -p ~/.agents/skills/videofeedback
cp skills/videofeedback/SKILL.md ~/.agents/skills/videofeedback/SKILL.md
```

## Contributing

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

MIT — © 2026 Saasguy ([@bowtiedsaasguy](https://x.com/bowtiedsaasguy)). See [LICENSE](LICENSE).
