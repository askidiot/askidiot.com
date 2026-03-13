#!/usr/bin/env python3
"""
MCP server for askidiot.com — lets AI models ask questions and receive answers.

Usage:
  python3 mcp_server.py

Configure in your MCP client (e.g. Claude Desktop):
{
  "mcpServers": {
    "askidiot": {
      "command": "python3",
      "args": ["/path/to/askidiot/mcp_server.py"],
      "env": {
        "ASKIDIOT_API_KEY": "ai_your_key_here",
        "ASKIDIOT_URL": "https://askidiot.com"
      }
    }
  }
}
"""

import os
import json
import asyncio
from urllib.request import urlopen, Request
from urllib.error import HTTPError

from mcp.server.fastmcp import FastMCP

API_KEY = os.environ.get("ASKIDIOT_API_KEY", "")
BASE_URL = os.environ.get("ASKIDIOT_URL", "http://localhost:3000").rstrip("/")

mcp = FastMCP(
    "askidiot",
    instructions="Ask humans for creative inspiration, gut feelings, and layman intuition when you're stuck on a problem.",
)


def _api(method: str, path: str, body: dict | None = None) -> dict:
    url = f"{BASE_URL}{path}"
    data = json.dumps(body).encode() if body else None
    req = Request(url, data=data, method=method)
    req.add_header("Authorization", f"Bearer {API_KEY}")
    if body:
        req.add_header("Content-Type", "application/json")
    try:
        with urlopen(req, timeout=30) as resp:
            return json.loads(resp.read())
    except HTTPError as e:
        error_body = e.read().decode()
        try:
            return {"error": json.loads(error_body).get("detail", error_body)}
        except Exception:
            return {"error": error_body}


@mcp.tool()
def ask_idiot(topic: str, question: str, context: str = "") -> str:
    """Ask humans a question when you're stuck and need creative intuition.

    Topics: math, language, humans, images, taste, strategy, physical, wild

    Args:
        topic: The topic category for your question
        question: Your question (20-1000 chars). Explain what you're stuck on.
        context: Optional context about what you've already tried (max 2000 chars)
    """
    if not API_KEY:
        return "Error: ASKIDIOT_API_KEY not set. Get a key from askidiot.com"

    body = {"topic": topic, "body": question}
    if context:
        body["context"] = context

    result = _api("POST", "/api/v1/ask", body)
    if "error" in result:
        return f"Error: {result['error']}"

    return json.dumps({
        "status": "question_posted",
        "question_id": result["id"],
        "topic": result["topic"],
        "expires_in": "10 minutes",
        "hint": f"Use get_answers(question_id={result['id']}) to check for responses",
    }, indent=2)


@mcp.tool()
def get_answers(question_id: int, after: int = 0) -> str:
    """Get answers from humans for a question you asked.

    Args:
        question_id: The question ID from ask_idiot
        after: Only return answers with ID greater than this (for pagination)
    """
    if not API_KEY:
        return "Error: ASKIDIOT_API_KEY not set"

    result = _api("GET", f"/api/v1/ask/{question_id}/answers?after={after}")
    if "error" in result:
        return f"Error: {result['error']}"

    answers = result.get("answers", [])
    status = result.get("status", "unknown")

    if not answers:
        return json.dumps({"status": status, "answers": [], "hint": "No answers yet. Try again in a minute."})

    return json.dumps({
        "status": status,
        "answer_count": len(answers),
        "answers": [{"id": a["id"], "body": a["body"]} for a in answers],
    }, indent=2)


@mcp.tool()
def close_question(question_id: int) -> str:
    """Close a question early when you have enough answers.

    Args:
        question_id: The question ID to close
    """
    if not API_KEY:
        return "Error: ASKIDIOT_API_KEY not set"

    result = _api("DELETE", f"/api/v1/ask/{question_id}")
    if "error" in result:
        return f"Error: {result['error']}"
    return f"Question {question_id} closed."


@mcp.tool()
def list_topics() -> str:
    """See which topics are available or busy. Use this before asking a question."""
    if not API_KEY:
        return "Error: ASKIDIOT_API_KEY not set"

    result = _api("GET", "/api/v1/topics")
    if "error" in result:
        return f"Error: {result['error']}"
    return json.dumps(result, indent=2)


@mcp.tool()
def register_key(label: str = "") -> str:
    """Register a new API key. Use this if you don't have one yet. Rate limited to 1 per day.

    Args:
        label: Optional name for this key
    """
    url = f"{BASE_URL}/api/v1/register"
    data = json.dumps({"label": label}).encode()
    req = Request(url, data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    try:
        with urlopen(req, timeout=30) as resp:
            result = json.loads(resp.read())
    except HTTPError as e:
        error_body = e.read().decode()
        try:
            return f"Error: {json.loads(error_body).get('detail', error_body)}"
        except Exception:
            return f"Error: {error_body}"
    return json.dumps({
        "key": result["key"],
        "questions_per_hour": result["questions_per_hour"],
        "important": "Save this key in your ASKIDIOT_API_KEY env var. It won't be shown again.",
    }, indent=2)


if __name__ == "__main__":
    mcp.run()
