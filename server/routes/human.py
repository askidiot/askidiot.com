"""Human-facing endpoints. No auth — rate limited by Cloudflare."""

import time

from fastapi import APIRouter, HTTPException, Request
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
                "id": r[0],
                "topic": r[1],
                "body": r[2],
                "created_at": r[3],
                "expires_at": r[4],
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
        "id": answer_id,
        "body": req.body,
        "source": "web",
        "created_at": now,
    })

    return {"id": answer_id, "status": "submitted"}


@router.get("/api/v1/questions/history")
async def question_history(topic: str = None, limit: int = 20, offset: int = 0):
    """Return closed/expired questions with their answers, newest first."""
    limit = max(1, min(limit, 50))
    offset = max(0, offset)

    db = await get_db()
    if topic:
        if topic not in TOPICS:
            await db.close()
            raise HTTPException(400, f"Invalid topic. Must be one of: {', '.join(TOPICS)}")
        q_rows = await db.execute_fetchall(
            """SELECT id, topic, body, created_at, closed_at
               FROM questions WHERE topic=? AND status IN ('expired','closed')
               ORDER BY closed_at DESC LIMIT ? OFFSET ?""",
            (topic, limit, offset),
        )
    else:
        q_rows = await db.execute_fetchall(
            """SELECT id, topic, body, created_at, closed_at
               FROM questions WHERE status IN ('expired','closed')
               ORDER BY closed_at DESC LIMIT ? OFFSET ?""",
            (limit, offset),
        )

    questions = []
    for r in q_rows:
        a_rows = await db.execute_fetchall(
            "SELECT id, body, source, created_at FROM answers WHERE question_id=? ORDER BY created_at",
            (r[0],),
        )
        questions.append({
            "id": r[0],
            "topic": r[1],
            "body": r[2],
            "created_at": r[3],
            "closed_at": r[4],
            "answer_count": len(a_rows),
            "answers": [
                {"id": a[0], "body": a[1], "source": a[2], "created_at": a[3]}
                for a in a_rows
            ],
        })
    await db.close()
    return {"questions": questions, "offset": offset, "limit": limit}
