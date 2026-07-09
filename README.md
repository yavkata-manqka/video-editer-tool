# Video Editor Tool

A simple local web app for trimming and joining video clips.

## Requirements

- Python 3.9+
- FFmpeg (must be on your `PATH`)

## Setup

```bash
pip install -r backend/requirements.txt
```

## Run

```bash
./run.sh
```

Then open **http://localhost:8000** in your browser.

## Usage

1. Upload a video file.
2. Set a start/end time and click "Add trimmed clip" (repeat for more clips,
   from the same or different uploads).
3. Reorder or remove clips in the list.
4. Click "Join & Export" to render the final video.
5. Click "Download final video".

Files are stored locally under `storage/` (uploads, trimmed clips, and
final exports).
