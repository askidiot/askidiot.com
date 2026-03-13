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
    created_by_ip TEXT,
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
QUESTION_TTL = 600  # 10 minutes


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
