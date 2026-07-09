from pathlib import Path

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles

from app.routers import interviews, jobs, professional, same_video
from app.services.age_profiles import AGE_PROFILES

app = FastAPI(title="AI Video Editor")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)

app.include_router(interviews.router)
app.include_router(professional.router)
app.include_router(same_video.router)
app.include_router(jobs.router)


@app.get("/api/health")
def health():
    return {"status": "ok"}


@app.get("/api/age-categories")
def age_categories():
    return [{"key": p.key, "label": p.label} for p in AGE_PROFILES.values()]


FRONTEND_DIST = Path(__file__).resolve().parent.parent.parent / "frontend" / "dist"
if FRONTEND_DIST.exists():
    app.mount("/assets", StaticFiles(directory=str(FRONTEND_DIST / "assets")), name="frontend-assets")

    @app.get("/{full_path:path}")
    def spa_fallback(full_path: str):
        candidate = FRONTEND_DIST / full_path
        if full_path and candidate.is_file():
            return FileResponse(candidate)
        return FileResponse(FRONTEND_DIST / "index.html")
