---
name: videofeedback
description: Inspect local Videofeedback macOS screen walkthrough recordings in ~/Movies/Videofeedback (timestamped transcript, 4x3 contact sheets, full-resolution UI stills, and clicked UI context) or launch/rebuild Videofeedback.app. Use when the user pastes a Videofeedback brief, mentions their latest recording/walkthrough, or asks to review recorded UI feedback.
---

# Videofeedback — Local UI Walkthrough Inspection

Recordings live in `~/Movies/Videofeedback/YYYY-MM-DD_HH-mm-ss/` (newest directory = latest recording).

Each session directory contains:
- `report.md` — Fused timeline mapping every spoken sentence to tile numbers (`#1`, `#2`, ...), active app, browser URL, and clicked UI elements.
- `montages/montage_NN.jpg` — 4x3 numbered contact sheets (12 tiles/sheet, `MM:SS` badges, subtle red cursor rings).
- `frames/frame_NNN.jpg` — Clean full-resolution screenshots (no overlays) corresponding to tile `#N`.
- `transcript.txt` — Timestamped local speech transcript.
- `review.json` — Machine-readable timeline, frames, context events, and word timings.
- `clipboard.txt` — Compact AI-ready summary auto-copied on Stop.
- `recording.mp4` — Hardware H.264 walkthrough video (paused gaps stitched out).

## Token-Efficient Inspection Workflow
1. If no session path was pasted, locate the newest folder under `~/Movies/Videofeedback/`.
2. Read `report.md` first (or `review.json` if you need exact cursor coordinates or word timings).
3. View `montages/montage_01.jpg` (and subsequent montages if present) to orient across the entire walkthrough in 1–2 image reads.
4. Only open specific full-resolution `frames/frame_NNN.jpg` files referenced by the relevant tile numbers when you need pixel-level UI text, layout, or styling detail.
5. Map the user's spoken feedback and clicked elements/URLs directly to the codebase and implement/verify the fix.

## Build / Launch App
- Launch installed app: `open /Applications/Videofeedback.app`
- Rebuild from repo root: `./scripts/build-app.sh`
