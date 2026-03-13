import asyncio
import time
from collections import defaultdict


class SSEManager:
    """Manages SSE connections for streaming answers to bots."""

    def __init__(self):
        # question_id -> list of asyncio.Queue
        self._subscribers: dict[int, list[asyncio.Queue]] = defaultdict(list)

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
        # Give subscribers a moment to read the close event
        await asyncio.sleep(0.1)
        if question_id in self._subscribers:
            del self._subscribers[question_id]


sse_manager = SSEManager()
