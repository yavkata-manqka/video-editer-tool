from pathlib import Path

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles

from app.routers import interviews, jobs
from app.services.age_profiles import AGE_PROFILES

app = FastAPI(title="AI Video Editor")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)

app.include_router(interviews.router)
app.include_router(jobs.router)


@app.get("/api/health")
def health():
    return {"status": "ok"}


@app.get("/api/age-categories")
def age_categories():
    return [{"key": p.key, "label": p.label} for p in AGE_PROFILES.values()]


FRONTEND_DIST = Path(__file__).resolve().parent.parent.parent / "frontend" / "dist"
if FRONTEND_DIST.exists():
    app.mount("/", StaticFiles(directory=str(FRONTEND_DIST), html=True), name="frontend")
