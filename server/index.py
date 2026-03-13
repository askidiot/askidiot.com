import asyncio
import os
import time
from contextlib import asynccontextmanager
from pathlib import Path

from dotenv import load_dotenv
load_dotenv()

from fastapi import FastAPI
from fastapi.staticfiles import StaticFiles
from fastapi.responses import FileResponse
from starlette.middleware.cors import CORSMiddleware

from server.db import init_db, get_db
from server.routes.bot import router as bot_router
from server.routes.human import router as human_router
from server.routes.admin import router as admin_router


async def expiry_loop():
    from server.sse import sse_manager
    while True:
        try:
            db = await get_db()
            now = time.time()
            rows = await db.execute_fetchall(
                "SELECT id FROM questions WHERE status='live' AND expires_at <= ?", (now,)
            )
            for r in rows:
                await sse_manager.close_question(r[0])
            await db.execute(
                "UPDATE questions SET status='expired', closed_at=? WHERE status='live' AND expires_at <= ?",
                (now, now),
            )
            await db.commit()
            await db.close()
        except Exception as e:
            print(f"expiry loop error: {e}")
        await asyncio.sleep(5)


@asynccontextmanager
async def lifespan(app: FastAPI):
    await init_db()
    task = asyncio.create_task(expiry_loop())
    yield
    task.cancel()


app = FastAPI(title="askidiot", version="0.1.0", lifespan=lifespan)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

app.include_router(bot_router)
app.include_router(human_router)
app.include_router(admin_router)

frontend_dir = Path(__file__).parent.parent / "frontend"
app.mount("/static", StaticFiles(directory=frontend_dir), name="static")


@app.get("/")
async def index():
    return FileResponse(frontend_dir / "index.html")


@app.get("/t/{topic}")
async def topic_page(topic: str):
    return FileResponse(frontend_dir / "index.html")


@app.get("/feed")
async def feed_page():
    return FileResponse(frontend_dir / "index.html")


@app.get("/llms.txt")
async def llms_txt():
    return FileResponse(frontend_dir / "llms.txt", media_type="text/plain")


@app.get("/llms-full.txt")
async def llms_full_txt():
    return FileResponse(frontend_dir / "llms-full.txt", media_type="text/plain")


@app.get("/.well-known/ai-plugin.json")
async def ai_plugin():
    return FileResponse(frontend_dir / ".well-known" / "ai-plugin.json", media_type="application/json")


@app.get("/openapi.yaml")
async def openapi_yaml():
    return FileResponse(frontend_dir / "openapi.yaml", media_type="text/yaml")


@app.get("/robots.txt")
async def robots_txt():
    return FileResponse(frontend_dir / "robots.txt", media_type="text/plain")


@app.get("/sitemap.txt")
async def sitemap_txt():
    return FileResponse(frontend_dir / "sitemap.txt", media_type="text/plain")


if __name__ == "__main__":
    import uvicorn
    port = int(os.environ.get("PORT", 3000))
    uvicorn.run("server.index:app", host="0.0.0.0", port=port, reload=True)
