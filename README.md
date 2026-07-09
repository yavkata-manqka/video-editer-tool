# Video Editor Tool

A simple local web app for trimming/joining video clips, plus an AI-assisted
"Smart Edit" mode.

## Requirements

- Python 3.9+
- FFmpeg (must be on your `PATH`)
- An Anthropic API key (only needed for the AI Smart Edit feature — get one
  at console.anthropic.com)

## Setup

```bash
pip install -r backend/requirements.txt
```

## Run

```bash
./run.sh
```

Then open **http://localhost:8000** in your browser.

## Manual editing

1. Upload a video file.
2. Set a start/end time and click "Add trimmed clip" (repeat for more clips,
   from the same or different uploads).
3. Reorder or remove clips in the list.
4. Click "Join & Export" to render the final video.
5. Click "Download final video".

## AI Smart Edit

Open the "AI Settings" panel at the top and paste your Anthropic API key
(saved locally, never sent anywhere else). Then, after uploading a video,
use the "AI Smart Edit" panel to:

- **Interview / Social media** — pick an audience age group; the edit gets a
  strong hook, engagement-focused captions/overlays, and pacing suited to
  that audience.
- **Professional / High quality** — pick a style (Movie, Teaser, Documentary,
  Corporate) for a more cinematic, subtler edit.
- **Match a reference video** — upload an example video and the tool
  analyzes its captions, color grade, and pacing, then applies a similar
  style to your footage (best-effort style match, not a literal clone).

You can also choose a caption style explicitly (or turn captions off) and
add free-text notes/instructions. The first run downloads a local speech
recognition model (Whisper) automatically — this needs internet access once.

Files are stored locally under `storage/` (uploads, trimmed clips, and
final exports). Your API key is stored locally in `storage/config.json`,
which is gitignored.
