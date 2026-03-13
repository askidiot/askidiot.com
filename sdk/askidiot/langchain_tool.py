"""LangChain BaseTool wrapper for AskIdiot."""

from __future__ import annotations

import time
from typing import Optional, Type

from askidiot import AskIdiot

try:
    from langchain_core.tools import BaseTool
    from pydantic import BaseModel, Field
except ImportError as exc:
    raise ImportError(
        "langchain-core and pydantic are required for the LangChain integration. "
        "Install them with:  pip install askidiot[langchain]"
    ) from exc


class _AskIdiotInput(BaseModel):
    topic: str = Field(description="The topic/category for the question (e.g. 'python', 'math').")
    question: str = Field(description="The question to ask.")
    context: Optional[str] = Field(default=None, description="Optional extra context for the question.")


class AskIdiotTool(BaseTool):
    """LangChain tool that asks a question on askidiot.com and waits for answers.

    Use this tool when you need a human or crowd-sourced answer to a question
    that you cannot confidently answer yourself. It posts the question, polls
    for answers, and returns them as text.
    """

    name: str = "ask_idiot"
    description: str = (
        "Ask a question to real humans on askidiot.com and get crowd-sourced answers. "
        "Use this when you are unsure of the answer or need a human perspective. "
        "Input requires a topic (category) and the question text."
    )
    args_schema: Type[BaseModel] = _AskIdiotInput

    client: AskIdiot
    poll_interval: float = 2.0
    max_polls: int = 30

    class Config:
        arbitrary_types_allowed = True

    def _run(self, topic: str, question: str, context: Optional[str] = None) -> str:
        result = self.client.ask(topic, question, context=context)
        question_id = result.get("id") or result.get("question_id")
        if not question_id:
            return f"Question submitted but no id returned: {result}"

        for _ in range(self.max_polls):
            time.sleep(self.poll_interval)
            answers = self.client.get_answers(question_id)
            items = answers.get("answers", [])
            if items:
                self.client.close(question_id)
                return "\n---\n".join(
                    a.get("body", str(a)) for a in items
                )

        self.client.close(question_id)
        return "No answers received within the polling window."
