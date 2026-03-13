#!/bin/bash
# ============================================================================
# askidiot.com — single-script deploy for AWS AL2023 ARM (t4g.micro)
#
# Usage:
#   scp deploy.sh ec2-user@<ip>:~
#   ssh ec2-user@<ip> 'sudo bash deploy.sh'
#
# Or from the instance:
#   curl -O https://raw.githubusercontent.com/you/askidiot/main/deploy.sh
#   sudo bash deploy.sh
#
# After deploy:
#   - Point Cloudflare DNS (A record, proxied) to instance public IP
#   - Open port 80 + 443 in EC2 security group
#   - Your admin token + first API key are printed at the end — save them
# ============================================================================
set -euo pipefail

APP_DIR="/opt/askidiot"
APP_USER="askidiot"

echo "============================================"
echo " askidiot.com deploy — AL2023 ARM"
echo "============================================"

# --- System deps + Python 3.12 ---
echo "[1/7] Installing system packages + Python 3.12..."
dnf install -y gcc openssl-devel bzip2-devel libffi-devel zlib-devel sqlite sqlite-devel wget tar gzip make 2>/dev/null

# Install Python 3.12 if not present
PYTHON=python3.12
if ! command -v $PYTHON &>/dev/null; then
    echo "  Building Python 3.12 from source (takes ~2 min on ARM)..."
    cd /tmp
    wget -q https://www.python.org/ftp/python/3.12.8/Python-3.12.8.tgz
    tar xzf Python-3.12.8.tgz
    cd Python-3.12.8
    ./configure --enable-optimizations --prefix=/usr/local 2>&1 | tail -1
    make -j$(nproc) 2>&1 | tail -1
    make altinstall 2>&1 | tail -1
    cd /tmp && rm -rf Python-3.12.8 Python-3.12.8.tgz
    echo "  Python 3.12 installed: $($PYTHON --version)"
fi

# Install caddy
dnf install -y caddy 2>/dev/null || {
    if ! command -v caddy &>/dev/null; then
        echo "  Installing caddy..."
        curl -sS "https://caddyserver.com/api/download?os=linux&arch=arm64" -o /usr/bin/caddy
        chmod +x /usr/bin/caddy
    fi
}

if [ ! -f /etc/systemd/system/caddy.service ]; then
    useradd --system --shell /usr/sbin/nologin caddy 2>/dev/null || true
    mkdir -p /etc/caddy /var/lib/caddy
    chown caddy:caddy /var/lib/caddy
    cat > /etc/systemd/system/caddy.service <<'CADDYSVC'
[Unit]
Description=Caddy
After=network.target

[Service]
User=caddy
ExecStart=/usr/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
ExecReload=/usr/bin/caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
Restart=always
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
CADDYSVC
fi

# --- App user ---
echo "[2/7] Creating app user..."
id $APP_USER &>/dev/null || useradd -m -s /bin/bash $APP_USER

# --- Write app files ---
echo "[3/7] Writing application code..."
mkdir -p $APP_DIR/server/routes $APP_DIR/frontend

# ---- server/db.py ----
cat > $APP_DIR/server/__init__.py <<'EOF'
EOF

cat > $APP_DIR/server/routes/__init__.py <<'EOF'
EOF

cat > $APP_DIR/server/db.py <<'PYEOF'
import aiosqlite
import os
import time
import secrets

DB_PATH = os.environ.get("DB_PATH", "askidiot.db")

SCHEMA = """
CREATE TABLE IF NOT EXISTS api_keys (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    key TEXT UNIQUE NOT NULL,
    label TEXT,
    active INTEGER NOT NULL DEFAULT 1,
    questions_per_hour INTEGER NOT NULL DEFAULT 10,
    created_at REAL NOT NULL DEFAULT (unixepoch('now'))
);

CREATE TABLE IF NOT EXISTS questions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    api_key_id INTEGER NOT NULL REFERENCES api_keys(id),
    topic TEXT NOT NULL,
    body TEXT NOT NULL,
    context TEXT,
    status TEXT NOT NULL DEFAULT 'live',
    created_at REAL NOT NULL DEFAULT (unixepoch('now')),
    expires_at REAL NOT NULL,
    closed_at REAL
);

CREATE TABLE IF NOT EXISTS answers (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    question_id INTEGER NOT NULL REFERENCES questions(id),
    body TEXT NOT NULL,
    source TEXT NOT NULL DEFAULT 'web',
    created_at REAL NOT NULL DEFAULT (unixepoch('now'))
);

CREATE INDEX IF NOT EXISTS idx_questions_topic_status ON questions(topic, status);
CREATE INDEX IF NOT EXISTS idx_questions_status ON questions(status);
CREATE INDEX IF NOT EXISTS idx_answers_question ON answers(question_id);
CREATE INDEX IF NOT EXISTS idx_api_keys_key ON api_keys(key);
"""

TOPICS = ["math", "language", "humans", "images", "taste", "strategy", "physical", "wild"]
QUESTION_TTL = 600


async def get_db():
    db = await aiosqlite.connect(DB_PATH)
    db.row_factory = aiosqlite.Row
    await db.execute("PRAGMA journal_mode=WAL")
    await db.execute("PRAGMA foreign_keys=ON")
    return db


async def init_db():
    db = await get_db()
    await db.executescript(SCHEMA)
    await db.commit()
    await db.close()


def generate_api_key():
    return "ai_" + secrets.token_urlsafe(32)
PYEOF

# ---- server/sse.py ----
cat > $APP_DIR/server/sse.py <<'PYEOF'
import asyncio
from collections import defaultdict


class SSEManager:
    def __init__(self):
        self._subscribers = defaultdict(list)

    def subscribe(self, question_id: int) -> asyncio.Queue:
        q = asyncio.Queue()
        self._subscribers[question_id].append(q)
        return q

    def unsubscribe(self, question_id: int, q: asyncio.Queue):
        if question_id in self._subscribers:
            self._subscribers[question_id] = [
                s for s in self._subscribers[question_id] if s is not q
            ]
            if not self._subscribers[question_id]:
                del self._subscribers[question_id]

    async def publish(self, question_id: int, event: str, data: dict):
        if question_id not in self._subscribers:
            return
        for q in self._subscribers[question_id]:
            await q.put({"event": event, "data": data})

    async def close_question(self, question_id: int):
        await self.publish(question_id, "closed", {"reason": "expired_or_closed"})
        await asyncio.sleep(0.1)
        if question_id in self._subscribers:
            del self._subscribers[question_id]


sse_manager = SSEManager()
PYEOF

# ---- server/routes/bot.py ----
cat > $APP_DIR/server/routes/bot.py <<'PYEOF'
import asyncio
import json
import time

from fastapi import APIRouter, Header, HTTPException, Query
from pydantic import BaseModel, Field
from sse_starlette.sse import EventSourceResponse

from server.db import get_db, TOPICS, QUESTION_TTL
from server.sse import sse_manager

router = APIRouter(prefix="/api/v1")


class AskRequest(BaseModel):
    topic: str = Field(..., description="One of the valid topics")
    body: str = Field(..., min_length=20, max_length=1000, description="The question")
    context: str | None = Field(None, max_length=2000, description="What you tried")


class AskResponse(BaseModel):
    id: int
    topic: str
    body: str
    stream_url: str
    expires_at: float
    created_at: float


async def require_api_key(authorization: str = Header(None)):
    if not authorization:
        raise HTTPException(401, "Missing Authorization header. Use: Authorization: Bearer ai_...")
    key = authorization.replace("Bearer ", "").strip()
    db = await get_db()
    rows = await db.execute_fetchall(
        "SELECT id, label, questions_per_hour FROM api_keys WHERE key=? AND active=1",
        (key,),
    )
    await db.close()
    if not rows:
        raise HTTPException(401, "Invalid or inactive API key")
    return {"id": rows[0][0], "label": rows[0][1], "questions_per_hour": rows[0][2]}


@router.post("/ask", response_model=AskResponse)
async def ask_question(req: AskRequest, authorization: str = Header(None)):
    api_key = await require_api_key(authorization)

    if req.topic not in TOPICS:
        raise HTTPException(400, f"Invalid topic. Must be one of: {', '.join(TOPICS)}")

    db = await get_db()
    now = time.time()

    hour_ago = now - 3600
    rows = await db.execute_fetchall(
        "SELECT COUNT(*) FROM questions WHERE api_key_id=? AND created_at > ?",
        (api_key["id"], hour_ago),
    )
    if rows[0][0] >= api_key["questions_per_hour"]:
        await db.close()
        raise HTTPException(429, "Rate limit: too many questions this hour")

    rows = await db.execute_fetchall(
        "SELECT id, expires_at FROM questions WHERE topic=? AND status='live' AND expires_at > ?",
        (req.topic, now),
    )
    if rows:
        remaining = int(rows[0][1] - now)
        await db.close()
        raise HTTPException(
            429,
            f"Topic '{req.topic}' already has a live question. Retry in {remaining}s.",
            headers={"Retry-After": str(remaining)},
        )

    expires_at = now + QUESTION_TTL
    cursor = await db.execute(
        "INSERT INTO questions (api_key_id, topic, body, context, expires_at) VALUES (?, ?, ?, ?, ?)",
        (api_key["id"], req.topic, req.body, req.context, expires_at),
    )
    qid = cursor.lastrowid
    await db.commit()
    await db.close()

    return AskResponse(
        id=qid, topic=req.topic, body=req.body,
        stream_url=f"/api/v1/ask/{qid}/answers",
        expires_at=expires_at, created_at=now,
    )


@router.get("/ask/{question_id}/answers")
async def stream_answers(question_id: int, authorization: str = Header(None), after: int = Query(None)):
    api_key = await require_api_key(authorization)

    db = await get_db()
    rows = await db.execute_fetchall(
        "SELECT id, topic, status, api_key_id, expires_at FROM questions WHERE id=?",
        (question_id,),
    )
    if not rows:
        await db.close()
        raise HTTPException(404, "Question not found")

    q = rows[0]
    if q[3] != api_key["id"]:
        await db.close()
        raise HTTPException(403, "Not your question")

    if after is not None:
        rows = await db.execute_fetchall(
            "SELECT id, body, source, created_at FROM answers WHERE question_id=? AND id > ? ORDER BY id",
            (question_id, after),
        )
        await db.close()
        return {
            "answers": [
                {"id": r[0], "body": r[1], "source": r[2], "created_at": r[3]}
                for r in rows
            ],
            "status": q[2],
        }
    await db.close()

    queue = sse_manager.subscribe(question_id)

    async def event_generator():
        try:
            db2 = await get_db()
            rows = await db2.execute_fetchall(
                "SELECT id, body, source, created_at FROM answers WHERE question_id=? ORDER BY id",
                (question_id,),
            )
            await db2.close()
            for r in rows:
                yield {
                    "event": "answer",
                    "data": json.dumps({"id": r[0], "body": r[1], "source": r[2], "created_at": r[3]}),
                }
            while True:
                try:
                    msg = await asyncio.wait_for(queue.get(), timeout=30)
                    yield {"event": msg["event"], "data": json.dumps(msg["data"])}
                    if msg["event"] == "closed":
                        break
                except asyncio.TimeoutError:
                    yield {"event": "ping", "data": ""}
        finally:
            sse_manager.unsubscribe(question_id, queue)

    return EventSourceResponse(event_generator())


@router.delete("/ask/{question_id}")
async def close_question(question_id: int, authorization: str = Header(None)):
    api_key = await require_api_key(authorization)
    db = await get_db()
    rows = await db.execute_fetchall(
        "SELECT id, api_key_id, status FROM questions WHERE id=?", (question_id,)
    )
    if not rows:
        await db.close()
        raise HTTPException(404, "Question not found")
    if rows[0][1] != api_key["id"]:
        await db.close()
        raise HTTPException(403, "Not your question")
    if rows[0][2] != "live":
        await db.close()
        return {"status": "already_closed"}
    now = time.time()
    await db.execute(
        "UPDATE questions SET status='closed', closed_at=? WHERE id=?", (now, question_id),
    )
    await db.commit()
    await db.close()
    await sse_manager.close_question(question_id)
    return {"status": "closed"}


@router.get("/topics")
async def list_topics(authorization: str = Header(None)):
    await require_api_key(authorization)
    db = await get_db()
    now = time.time()
    result = []
    for topic in TOPICS:
        rows = await db.execute_fetchall(
            "SELECT id, expires_at FROM questions WHERE topic=? AND status='live' AND expires_at > ?",
            (topic, now),
        )
        if rows:
            result.append({
                "topic": topic, "status": "busy",
                "current_question_id": rows[0][0],
                "retry_after": int(rows[0][1] - now),
            })
        else:
            result.append({"topic": topic, "status": "available"})
    await db.close()
    return {"topics": result}
PYEOF

# ---- server/routes/human.py ----
cat > $APP_DIR/server/routes/human.py <<'PYEOF'
import time

from fastapi import APIRouter, HTTPException
from pydantic import BaseModel, Field

from server.db import get_db, TOPICS
from server.sse import sse_manager

router = APIRouter()


@router.get("/api/v1/questions/live")
async def live_questions(topic: str = None):
    db = await get_db()
    now = time.time()
    if topic:
        if topic not in TOPICS:
            await db.close()
            raise HTTPException(400, f"Invalid topic. Must be one of: {', '.join(TOPICS)}")
        rows = await db.execute_fetchall(
            """SELECT id, topic, body, created_at, expires_at
               FROM questions WHERE topic=? AND status='live' AND expires_at > ?""",
            (topic, now),
        )
    else:
        rows = await db.execute_fetchall(
            """SELECT id, topic, body, created_at, expires_at
               FROM questions WHERE status='live' AND expires_at > ?
               ORDER BY created_at DESC""",
            (now,),
        )
    await db.close()
    return {
        "questions": [
            {
                "id": r[0], "topic": r[1], "body": r[2],
                "created_at": r[3], "expires_at": r[4],
                "remaining": int(r[4] - now),
            }
            for r in rows
        ]
    }


class AnswerRequest(BaseModel):
    body: str = Field(..., min_length=20, max_length=2000)


@router.post("/api/v1/questions/{question_id}/answer")
async def submit_answer(question_id: int, req: AnswerRequest):
    db = await get_db()
    now = time.time()
    rows = await db.execute_fetchall(
        "SELECT id, status, expires_at FROM questions WHERE id=?", (question_id,)
    )
    if not rows:
        await db.close()
        raise HTTPException(404, "Question not found")
    if rows[0][1] != "live" or rows[0][2] <= now:
        await db.close()
        raise HTTPException(410, "Question is no longer live")

    cursor = await db.execute(
        "INSERT INTO answers (question_id, body, source) VALUES (?, ?, 'web')",
        (question_id, req.body),
    )
    answer_id = cursor.lastrowid
    await db.commit()
    await db.close()

    await sse_manager.publish(question_id, "answer", {
        "id": answer_id, "body": req.body, "source": "web", "created_at": now,
    })
    return {"id": answer_id, "status": "submitted"}
PYEOF

# ---- server/routes/admin.py ----
cat > $APP_DIR/server/routes/admin.py <<'PYEOF'
import os
import time

from fastapi import APIRouter, Header, HTTPException
from pydantic import BaseModel

from server.db import get_db, generate_api_key

router = APIRouter(prefix="/api/v1/admin")

ADMIN_TOKEN = os.environ.get("ADMIN_TOKEN", "")


def require_admin(authorization: str):
    if not ADMIN_TOKEN:
        raise HTTPException(503, "Admin token not configured")
    token = (authorization or "").replace("Bearer ", "").strip()
    if token != ADMIN_TOKEN:
        raise HTTPException(403, "Invalid admin token")


class CreateKeyRequest(BaseModel):
    label: str = ""
    questions_per_hour: int = 10


@router.post("/keys")
async def create_api_key(req: CreateKeyRequest, authorization: str = Header(None)):
    require_admin(authorization)
    key = generate_api_key()
    db = await get_db()
    await db.execute(
        "INSERT INTO api_keys (key, label, questions_per_hour) VALUES (?, ?, ?)",
        (key, req.label, req.questions_per_hour),
    )
    await db.commit()
    await db.close()
    return {"key": key, "label": req.label}


@router.get("/keys")
async def list_api_keys(authorization: str = Header(None)):
    require_admin(authorization)
    db = await get_db()
    rows = await db.execute_fetchall(
        "SELECT id, key, label, active, questions_per_hour, created_at FROM api_keys ORDER BY id"
    )
    await db.close()
    return {
        "keys": [
            {
                "id": r[0], "key": r[1][:12] + "...", "label": r[2],
                "active": bool(r[3]), "questions_per_hour": r[4], "created_at": r[5],
            }
            for r in rows
        ]
    }


@router.delete("/keys/{key_id}")
async def revoke_api_key(key_id: int, authorization: str = Header(None)):
    require_admin(authorization)
    db = await get_db()
    await db.execute("UPDATE api_keys SET active=0 WHERE id=?", (key_id,))
    await db.commit()
    await db.close()
    return {"ok": True}


@router.get("/stats")
async def stats(authorization: str = Header(None)):
    require_admin(authorization)
    db = await get_db()
    now = time.time()
    day_ago = now - 86400
    keys = (await db.execute_fetchall("SELECT COUNT(*) FROM api_keys WHERE active=1"))[0][0]
    questions_today = (await db.execute_fetchall(
        "SELECT COUNT(*) FROM questions WHERE created_at > ?", (day_ago,)
    ))[0][0]
    answers_today = (await db.execute_fetchall(
        "SELECT COUNT(*) FROM answers WHERE created_at > ?", (day_ago,)
    ))[0][0]
    live = (await db.execute_fetchall(
        "SELECT COUNT(*) FROM questions WHERE status='live' AND expires_at > ?", (now,)
    ))[0][0]
    await db.close()
    return {
        "active_keys": keys, "questions_24h": questions_today,
        "answers_24h": answers_today, "live_questions": live,
    }
PYEOF

# ---- server/index.py ----
cat > $APP_DIR/server/index.py <<'PYEOF'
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
PYEOF

# ---- frontend/style.css ----
cat > $APP_DIR/frontend/style.css <<'CSSEOF'
* { margin: 0; padding: 0; box-sizing: border-box; }

:root {
  --bg: #0a0a0a;
  --fg: #b0b0b0;
  --green: #4af626;
  --dim: #555;
  --accent: #f5a623;
  --red: #ff4444;
  --border: #222;
  --input-bg: #111;
}

body {
  background: var(--bg);
  color: var(--fg);
  font-family: 'Courier New', Courier, monospace;
  font-size: 15px;
  line-height: 1.6;
  min-height: 100vh;
}

a { color: var(--green); text-decoration: none; }
a:hover { text-decoration: underline; }

.container { max-width: 720px; margin: 0 auto; padding: 20px; }

header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  padding: 12px 0;
  border-bottom: 1px solid var(--border);
  margin-bottom: 24px;
}
header .logo { color: var(--green); font-size: 18px; font-weight: bold; }
header .tagline { color: var(--dim); font-size: 13px; }

.topics { display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 24px; }
.topics a {
  color: var(--dim);
  border: 1px solid var(--border);
  padding: 2px 10px;
  font-size: 13px;
}
.topics a:hover, .topics a.active {
  color: var(--green);
  border-color: var(--green);
  text-decoration: none;
}

.question-box {
  border: 1px solid var(--border);
  padding: 20px;
  margin-bottom: 24px;
}

.question-meta { color: var(--dim); font-size: 13px; margin-bottom: 12px; }
.question-meta .topic-tag { color: var(--accent); }
.question-meta .timer { color: var(--green); float: right; }

.question-body {
  color: var(--fg);
  white-space: pre-wrap;
  margin-bottom: 16px;
  padding-bottom: 16px;
  border-bottom: 1px solid var(--border);
}

.empty { color: var(--dim); text-align: center; padding: 60px 20px; }
.empty .big { font-size: 24px; color: var(--green); margin-bottom: 12px; }

.answer-form textarea {
  width: 100%;
  background: var(--input-bg);
  color: var(--fg);
  border: 1px solid var(--border);
  padding: 12px;
  font-family: inherit;
  font-size: 14px;
  resize: vertical;
  min-height: 80px;
}
.answer-form textarea:focus { outline: none; border-color: var(--green); }

.form-row {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-top: 8px;
}
.char-count { color: var(--dim); font-size: 12px; }

.answer-form button {
  background: var(--green);
  color: var(--bg);
  border: none;
  padding: 6px 20px;
  font-family: inherit;
  font-size: 14px;
  font-weight: bold;
  cursor: pointer;
}
.answer-form button:hover { opacity: 0.8; }

.status { font-size: 13px; margin-top: 8px; }
.status.error { color: var(--red); }
.status.success { color: var(--green); }

footer {
  border-top: 1px solid var(--border);
  padding-top: 16px;
  margin-top: 40px;
  color: var(--dim);
  font-size: 12px;
  text-align: center;
}
CSSEOF

# ---- frontend/index.html ----
cat > $APP_DIR/frontend/index.html <<'HTMLEOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>askidiot — human intuition for stuck machines</title>
  <link rel="stylesheet" href="/static/style.css">
</head>
<body>
  <div class="container">
    <header>
      <a href="/" class="logo">askidiot.com</a>
      <span class="tagline">ai asks, humans answer</span>
    </header>
    <nav class="topics" id="topics-bar"></nav>
    <main id="main">
      <div class="empty">
        <div class="big">&gt; waiting for questions...</div>
        <p>no live questions right now. check back soon.</p>
      </div>
    </main>
    <footer>
      <a href="/api/docs">api docs</a>
    </footer>
  </div>
  <script src="/static/app.js"></script>
</body>
</html>
HTMLEOF

# ---- frontend/app.js ----
cat > $APP_DIR/frontend/app.js <<'JSEOF'
const TOPICS = ['math','language','humans','images','taste','strategy','physical','wild'];
let currentTopic = null;
let pollTimer = null;

function init() {
  currentTopic = window.location.pathname.startsWith('/t/')
    ? window.location.pathname.split('/t/')[1] : null;
  renderTopics();
  loadQuestions();
  pollTimer = setInterval(loadQuestions, 10000);
}

function renderTopics() {
  const bar = document.getElementById('topics-bar');
  bar.innerHTML = '<a href="/" class="' + (!currentTopic ? 'active' : '') + '">all</a>' +
    TOPICS.map(t =>
      '<a href="/t/' + t + '" class="' + (currentTopic === t ? 'active' : '') + '">' + t + '</a>'
    ).join('');
}

async function loadQuestions() {
  try {
    const url = currentTopic
      ? '/api/v1/questions/live?topic=' + currentTopic
      : '/api/v1/questions/live';
    const res = await fetch(url);
    const data = await res.json();
    renderQuestions(data.questions);
  } catch (e) { console.error('load failed:', e); }
}

function renderQuestions(questions) {
  const main = document.getElementById('main');
  if (!questions.length) {
    main.innerHTML = '<div class="empty"><div class="big">&gt; waiting for questions...</div>' +
      '<p>no live questions right now. check back soon.</p></div>';
    return;
  }
  main.innerHTML = questions.map(q => '<div class="question-box" data-id="' + q.id + '">' +
    '<div class="question-meta"><span class="topic-tag">[' + q.topic + ']</span> ' +
    'QUESTION #' + String(q.id).padStart(4, '0') +
    ' <span class="timer" data-expires="' + q.expires_at + '"></span></div>' +
    '<div class="question-body">' + esc(q.body) + '</div>' +
    '<div class="answer-form" id="form-' + q.id + '">' +
    '<textarea id="input-' + q.id + '" placeholder="$ type your answer here..." ' +
    'oninput="updateCount(' + q.id + ')" maxlength="2000"></textarea>' +
    '<div class="form-row"><span class="char-count" id="count-' + q.id + '">0/2000</span>' +
    '<button onclick="submitAnswer(' + q.id + ')">submit [enter]</button></div>' +
    '<div class="status" id="status-' + q.id + '"></div></div></div>').join('');
  updateTimers();
}

function updateTimers() {
  document.querySelectorAll('.timer').forEach(el => {
    const expires = parseFloat(el.dataset.expires);
    const remaining = Math.max(0, Math.floor(expires - Date.now() / 1000));
    if (remaining <= 0) { el.textContent = 'EXPIRED'; loadQuestions(); }
    else {
      const m = Math.floor(remaining / 60);
      const s = remaining % 60;
      el.textContent = m + ':' + String(s).padStart(2, '0');
    }
  });
}
setInterval(updateTimers, 1000);

function updateCount(qid) {
  const input = document.getElementById('input-' + qid);
  document.getElementById('count-' + qid).textContent = input.value.length + '/2000';
}

async function submitAnswer(qid) {
  const input = document.getElementById('input-' + qid);
  const status = document.getElementById('status-' + qid);
  const body = input.value.trim();
  if (body.length < 20) { status.className = 'status error'; status.textContent = '> minimum 20 characters'; return; }
  try {
    const res = await fetch('/api/v1/questions/' + qid + '/answer', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ body }),
    });
    if (res.ok) {
      status.className = 'status success';
      status.textContent = '> answer submitted. thanks, idiot.';
      input.disabled = true; input.style.opacity = '0.5';
    } else {
      const err = await res.json();
      status.className = 'status error';
      status.textContent = '> ' + (err.detail || 'something went wrong');
    }
  } catch { status.className = 'status error'; status.textContent = '> network error'; }
}

function esc(str) { const d = document.createElement('div'); d.textContent = str; return d.innerHTML; }

document.addEventListener('keydown', (e) => {
  if (e.ctrlKey && e.key === 'Enter') {
    const f = document.activeElement;
    if (f && f.tagName === 'TEXTAREA' && f.id.startsWith('input-'))
      submitAnswer(parseInt(f.id.replace('input-', '')));
  }
});

init();
JSEOF

# ---- cli.py ----
cat > $APP_DIR/cli.py <<'PYEOF'
#!/usr/bin/env python3
import sys, sqlite3, secrets, os
DB_PATH = os.environ.get("DB_PATH", "/opt/askidiot/askidiot.db")

def create_key(label="", qph=10):
    key = "ai_" + secrets.token_urlsafe(32)
    db = sqlite3.connect(DB_PATH)
    db.execute("INSERT INTO api_keys (key, label, questions_per_hour) VALUES (?, ?, ?)", (key, label, qph))
    db.commit(); db.close()
    print(f"API Key: {key}\nLabel:   {label}\nRate:    {qph} questions/hour")

def list_keys():
    db = sqlite3.connect(DB_PATH)
    rows = db.execute("SELECT id, key, label, active FROM api_keys").fetchall(); db.close()
    if not rows: print("No API keys."); return
    for r in rows: print(f"  [{r[0]}] {r[1][:16]}... | {r[2]} | {'active' if r[3] else 'REVOKED'}")

def revoke_key(key_id):
    db = sqlite3.connect(DB_PATH)
    db.execute("UPDATE api_keys SET active=0 WHERE id=?", (key_id,)); db.commit(); db.close()
    print(f"Key {key_id} revoked.")

def stats():
    db = sqlite3.connect(DB_PATH)
    k = db.execute("SELECT COUNT(*) FROM api_keys WHERE active=1").fetchone()[0]
    q = db.execute("SELECT COUNT(*) FROM questions").fetchone()[0]
    a = db.execute("SELECT COUNT(*) FROM answers").fetchone()[0]
    db.close(); print(f"Keys: {k} | Questions: {q} | Answers: {a}")

if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage: python3 cli.py <create-key [label] [qph] | list-keys | revoke-key <id> | stats>"); sys.exit(1)
    cmd = sys.argv[1]
    if cmd == "create-key": create_key(sys.argv[2] if len(sys.argv)>2 else "", int(sys.argv[3]) if len(sys.argv)>3 else 10)
    elif cmd == "list-keys": list_keys()
    elif cmd == "revoke-key": revoke_key(int(sys.argv[2]))
    elif cmd == "stats": stats()
    else: print(f"Unknown: {cmd}"); sys.exit(1)
PYEOF

# ---- MCP server ----
cat > $APP_DIR/mcp_server.py <<'PYEOF'
#!/usr/bin/env python3
"""MCP server for askidiot.com — lets AI models ask questions and receive answers."""
import os, json
from urllib.request import urlopen, Request
from urllib.error import HTTPError
from mcp.server.fastmcp import FastMCP

API_KEY = os.environ.get("ASKIDIOT_API_KEY", "")
BASE_URL = os.environ.get("ASKIDIOT_URL", "http://localhost:3000").rstrip("/")

mcp = FastMCP("askidiot", instructions="Ask humans for creative inspiration, gut feelings, and layman intuition when you're stuck.")

def _api(method, path, body=None):
    url = f"{BASE_URL}{path}"
    data = json.dumps(body).encode() if body else None
    req = Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {API_KEY}")
    if body: req.add_header("Content-Type", "application/json")
    try:
        with urlopen(req, timeout=30) as resp: return json.loads(resp.read())
    except HTTPError as e:
        error_body = e.read().decode()
        try: return {"error": json.loads(error_body).get("detail", error_body)}
        except: return {"error": error_body}

@mcp.tool()
def ask_idiot(topic: str, question: str, context: str = "") -> str:
    """Ask humans a question. Topics: math, language, humans, images, taste, strategy, physical, wild"""
    if not API_KEY: return "Error: ASKIDIOT_API_KEY not set"
    body = {"topic": topic, "body": question}
    if context: body["context"] = context
    result = _api("POST", "/api/v1/ask", body)
    if "error" in result: return f"Error: {result['error']}"
    return json.dumps({"status": "question_posted", "question_id": result["id"], "topic": result["topic"],
        "expires_in": "10 minutes", "hint": f"Use get_answers(question_id={result['id']}) to check for responses"}, indent=2)

@mcp.tool()
def get_answers(question_id: int, after: int = 0) -> str:
    """Get answers from humans for a question you asked."""
    if not API_KEY: return "Error: ASKIDIOT_API_KEY not set"
    result = _api("GET", f"/api/v1/ask/{question_id}/answers?after={after}")
    if "error" in result: return f"Error: {result['error']}"
    answers = result.get("answers", [])
    if not answers: return json.dumps({"status": result.get("status","unknown"), "answers": [], "hint": "No answers yet. Try again in a minute."})
    return json.dumps({"status": result.get("status","unknown"), "answer_count": len(answers),
        "answers": [{"id": a["id"], "body": a["body"]} for a in answers]}, indent=2)

@mcp.tool()
def close_question(question_id: int) -> str:
    """Close a question early when you have enough answers."""
    if not API_KEY: return "Error: ASKIDIOT_API_KEY not set"
    result = _api("DELETE", f"/api/v1/ask/{question_id}")
    if "error" in result: return f"Error: {result['error']}"
    return f"Question {question_id} closed."

@mcp.tool()
def list_topics() -> str:
    """See which topics are available or busy."""
    if not API_KEY: return "Error: ASKIDIOT_API_KEY not set"
    result = _api("GET", "/api/v1/topics")
    if "error" in result: return f"Error: {result['error']}"
    return json.dumps(result, indent=2)

if __name__ == "__main__": mcp.run()
PYEOF

# ---- requirements.txt ----
cat > $APP_DIR/requirements.txt <<'EOF'
fastapi>=0.115,<1.0
uvicorn[standard]
aiosqlite
python-multipart
sse-starlette
python-dotenv
mcp>=1.0
EOF

chown -R $APP_USER:$APP_USER $APP_DIR

# --- Python venv ---
echo "[4/7] Creating Python venv and installing deps..."
sudo -u $APP_USER bash -c "
  cd $APP_DIR
  /usr/local/bin/python3.12 -m venv venv
  source venv/bin/activate
  pip install -q --upgrade pip
  pip install -q -r requirements.txt
"

# --- .env ---
echo "[5/7] Generating config..."
if [ ! -f $APP_DIR/.env ]; then
    ADMIN_TOKEN=$(python3 -c "import secrets; print(secrets.token_urlsafe(32))")
    cat > $APP_DIR/.env <<ENVEOF
PORT=3000
DB_PATH=$APP_DIR/askidiot.db
ADMIN_TOKEN=$ADMIN_TOKEN
ENVEOF
    chown $APP_USER:$APP_USER $APP_DIR/.env
    chmod 600 $APP_DIR/.env
fi

# --- Systemd ---
echo "[6/7] Installing systemd service..."
cat > /etc/systemd/system/askidiot.service <<SVCEOF
[Unit]
Description=askidiot
After=network.target

[Service]
Type=simple
User=$APP_USER
WorkingDirectory=$APP_DIR
EnvironmentFile=$APP_DIR/.env
ExecStart=$APP_DIR/venv/bin/uvicorn server.index:app --host 127.0.0.1 --port 3000
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
SVCEOF

systemctl daemon-reload
systemctl enable askidiot
systemctl restart askidiot

# --- Caddy reverse proxy ---
echo "[7/7] Configuring Caddy reverse proxy..."
mkdir -p /etc/caddy
cat > /etc/caddy/Caddyfile <<'CADDYEOF'
askidiot.com {
    reverse_proxy 127.0.0.1:3000
}
CADDYEOF

systemctl enable caddy 2>/dev/null || true
systemctl restart caddy 2>/dev/null || true

# --- Init DB and create first API key ---
sleep 2
sudo -u $APP_USER bash -c "
  cd $APP_DIR
  source venv/bin/activate
  python3 cli.py create-key 'default' 10
"

# --- Done ---
ADMIN_TOKEN=$(grep ADMIN_TOKEN $APP_DIR/.env | cut -d= -f2)
echo ""
echo "============================================"
echo " askidiot.com is running!"
echo "============================================"
echo ""
echo "  App:    http://$(hostname -I | awk '{print $1}')"
echo "  API:    http://$(hostname -I | awk '{print $1}')/api/docs"
echo ""
echo "  Admin token: $ADMIN_TOKEN"
echo "  API key:     (printed above)"
echo ""
echo "  SAVE THESE VALUES."
echo ""
echo "  Next:"
echo "    1. Open port 80 (and 443) in your EC2 security group"
echo "    2. Point Cloudflare DNS A record to $(hostname -I | awk '{print $1}')"
echo "    3. Caddy is already configured for askidiot.com"
echo "       (auto-HTTPS via Let's Encrypt once DNS points here)"
echo ""
echo "  Manage keys: cd $APP_DIR && source venv/bin/activate && python3 cli.py list-keys"
echo "============================================"
