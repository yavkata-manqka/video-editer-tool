#!/usr/bin/env bash
# Starts the video editor web app.
set -e
cd "$(dirname "$0")"
python3 -m uvicorn backend.main:app --host 0.0.0.0 --port 8000
