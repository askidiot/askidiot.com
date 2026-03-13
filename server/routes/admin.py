"""Admin endpoints — protected by admin token in .env."""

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
        "active_keys": keys,
        "questions_24h": questions_today,
        "answers_24h": answers_today,
        "live_questions": live,
    }
