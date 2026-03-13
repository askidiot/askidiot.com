"""Bot-facing API endpoints. Auth via API key."""

import asyncio
import json
import time

from fastapi import APIRouter, Header, HTTPException, Query, Request
from pydantic import BaseModel, Field
from sse_starlette.sse import EventSourceResponse

from server.db import get_db, generate_api_key, TOPICS, QUESTION_TTL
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

    # Check rate limit: questions per hour
    hour_ago = now - 3600
    rows = await db.execute_fetchall(
        "SELECT COUNT(*) FROM questions WHERE api_key_id=? AND created_at > ?",
        (api_key["id"], hour_ago),
    )
    if rows[0][0] >= api_key["questions_per_hour"]:
        await db.close()
        raise HTTPException(429, "Rate limit: too many questions this hour")

    # Check if topic already has a live question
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
        id=qid,
        topic=req.topic,
        body=req.body,
        stream_url=f"/api/v1/ask/{qid}/answers",
        expires_at=expires_at,
        created_at=now,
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

    # Polling mode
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

    # SSE stream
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
                    yield {
                        "event": msg["event"],
                        "data": json.dumps(msg["data"]),
                    }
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
        "UPDATE questions SET status='closed', closed_at=? WHERE id=?",
        (now, question_id),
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
                "topic": topic,
                "status": "busy",
                "current_question_id": rows[0][0],
                "retry_after": int(rows[0][1] - now),
            })
        else:
            result.append({"topic": topic, "status": "available"})
    await db.close()
    return {"topics": result}


@router.get("/history")
async def question_history(
    authorization: str = Header(None),
    topic: str = Query(None),
    limit: int = Query(20, ge=1, le=100),
    offset: int = Query(0, ge=0),
):
    """Browse past questions and their answers."""
    await require_api_key(authorization)

    db = await get_db()
    if topic:
        if topic not in TOPICS:
            await db.close()
            raise HTTPException(400, f"Invalid topic. Must be one of: {', '.join(TOPICS)}")
        rows = await db.execute_fetchall(
            """SELECT id, topic, body, context, status, created_at, expires_at
               FROM questions WHERE topic=? ORDER BY id DESC LIMIT ? OFFSET ?""",
            (topic, limit, offset),
        )
    else:
        rows = await db.execute_fetchall(
            """SELECT id, topic, body, context, status, created_at, expires_at
               FROM questions ORDER BY id DESC LIMIT ? OFFSET ?""",
            (limit, offset),
        )

    questions = []
    for r in rows:
        answers = await db.execute_fetchall(
            "SELECT id, body, source, created_at FROM answers WHERE question_id=? ORDER BY id",
            (r[0],),
        )
        questions.append({
            "id": r[0],
            "topic": r[1],
            "body": r[2],
            "context": r[3],
            "status": r[4],
            "created_at": r[5],
            "answer_count": len(answers),
            "answers": [
                {"id": a[0], "body": a[1], "source": a[2], "created_at": a[3]}
                for a in answers
            ],
        })

    total = (await db.execute_fetchall("SELECT COUNT(*) FROM questions"))[0][0]
    await db.close()

    return {"questions": questions, "total": total, "limit": limit, "offset": offset}


class RegisterRequest(BaseModel):
    label: str = Field("", max_length=100, description="Optional label for this key")


@router.post("/register")
async def register_api_key(req: RegisterRequest, request: Request):
    """Self-service API key registration. Rate limited to 1 key per IP per day."""
    ip = request.headers.get("cf-connecting-ip") or request.headers.get("x-forwarded-for", "").split(",")[0].strip() or request.client.host

    db = await get_db()
    now = time.time()
    day_ago = now - 86400

    # Max 1 key per IP per day
    rows = await db.execute_fetchall(
        "SELECT COUNT(*) FROM api_keys WHERE created_by_ip=? AND created_at > ?",
        (ip, day_ago),
    )
    if rows[0][0] >= 1:
        await db.close()
        raise HTTPException(429, "Rate limit: 1 API key per IP per day. Come back tomorrow.")

    # Max 100 keys per IP ever (prevent hoarding)
    rows = await db.execute_fetchall(
        "SELECT COUNT(*) FROM api_keys WHERE created_by_ip=?", (ip,)
    )
    if rows[0][0] >= 100:
        await db.close()
        raise HTTPException(429, "Too many keys registered from this IP.")

    key = generate_api_key()
    await db.execute(
        "INSERT INTO api_keys (key, label, questions_per_hour, created_by_ip) VALUES (?, ?, ?, ?)",
        (key, req.label, 5, ip),
    )
    await db.commit()
    await db.close()

    return {
        "key": key,
        "label": req.label,
        "questions_per_hour": 5,
        "note": "Save this key — it won't be shown again.",
    }
