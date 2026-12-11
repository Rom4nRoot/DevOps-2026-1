import os
import socket
from contextlib import closing

from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest
from sqlalchemy import text
from starlette.responses import JSONResponse, Response

from .database import SessionLocal
from .observability import DATABASE_READY, ObserveRequests
from .routes import discs, musicians, sales, users

app = FastAPI(
    title="Music Store API", description="API for music store management system", version="0.1.0"
)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

app.include_router(users.router)
app.include_router(musicians.router)
app.include_router(discs.router)
app.include_router(sales.router)

INSTANCE_ID = os.environ.get("INSTANCE_ID") or socket.gethostname()


app.add_middleware(ObserveRequests, instance_id=INSTANCE_ID)


APP_VERSION = os.environ.get("APP_VERSION", "dev")
GIT_SHA = os.environ.get("GIT_SHA", "unknown")


@app.get("/version")
def version():
    """Версия работающего приложения: тег образа и коммит (Лаб. 6)."""
    return {"version": APP_VERSION, "commit": GIT_SHA, "instance": INSTANCE_ID}


@app.get("/health")
def healthcheck(request: Request):
    try:
        with closing(SessionLocal()) as db:
            db.execute(text("SELECT 1"))
    except Exception:
        DATABASE_READY.set(0)
        request.state.failed_dependency = "database"
        return JSONResponse(
            status_code=503,
            content={
                "status": "error",
                "database": "disconnected",
                "error": "database is down",
            },
        )
    DATABASE_READY.set(1)
    return {"status": "ok", "database": "connected"}


@app.get("/metrics", include_in_schema=False)
def metrics():
    return Response(generate_latest(), headers={"Content-Type": CONTENT_TYPE_LATEST})


app.mount("/static", StaticFiles(directory="../frontend"), name="static")


@app.get("/")
async def read_index():
    return FileResponse("../frontend/index.html")
