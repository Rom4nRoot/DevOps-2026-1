import os
import socket

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles
from sqlalchemy import text
from starlette.responses import JSONResponse

from .database import SessionLocal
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


@app.middleware("http")
async def add_instance_id_header(request, call_next):
    """Показывает, какой экземпляр приложения обработал запрос (Лаб. 4)."""
    response = await call_next(request)
    response.headers["X-Instance-ID"] = INSTANCE_ID
    return response


APP_VERSION = os.environ.get("APP_VERSION", "dev")
GIT_SHA = os.environ.get("GIT_SHA", "unknown")


@app.get("/version")
def version():
    """Версия работающего приложения: тег образа и коммит (Лаб. 6)."""
    return {"version": APP_VERSION, "commit": GIT_SHA, "instance": INSTANCE_ID}


@app.get("/health")
def healthcheck():
    db = SessionLocal()
    try:
        db.execute(text("SELECT 1"))
        return {"status": "ok", "database": "connected"}
    except Exception as e:
        return JSONResponse(
            status_code=503,
            content={"status": "error", "database": "disconnected", "error": str(e)},
        )
    finally:
        db.close()


app.mount("/static", StaticFiles(directory="../frontend"), name="static")


@app.get("/")
async def read_index():
    return FileResponse("../frontend/index.html")
