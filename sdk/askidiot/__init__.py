"""AskIdiot SDK — lightweight Python client for askidiot.com."""

import json
import time
import urllib.request
import urllib.error
import urllib.parse

__all__ = ["AskIdiot", "AskIdiotError"]


class AskIdiotError(Exception):
    """Raised when an API request fails."""

    def __init__(self, message, status_code=None, body=None):
        self.status_code = status_code
        self.body = body
        super().__init__(message)


class AskIdiot:
    """Client for the askidiot.com API.

    Usage::

        client = AskIdiot(api_key="ak_...")
        result = client.ask("python", "How do I reverse a list?")
    """

    def __init__(self, api_key: str, base_url: str = "https://askidiot.com"):
        self.api_key = api_key
        self.base_url = base_url.rstrip("/")

    # ------------------------------------------------------------------
    # Internal helpers
    # ------------------------------------------------------------------

    def _url(self, path: str, params: dict = None) -> str:
        url = f"{self.base_url}{path}"
        if params:
            filtered = {k: v for k, v in params.items() if v is not None}
            if filtered:
                url += "?" + urllib.parse.urlencode(filtered)
        return url

    def _request(self, method: str, path: str, *, params: dict = None, body: dict = None) -> dict:
        url = self._url(path, params)
        data = json.dumps(body).encode() if body is not None else None
        headers = {
            "Authorization": f"Bearer {self.api_key}",
            "Content-Type": "application/json",
            "Accept": "application/json",
        }
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req) as resp:
                return json.loads(resp.read().decode())
        except urllib.error.HTTPError as exc:
            resp_body = None
            try:
                resp_body = exc.read().decode()
            except Exception:
                pass
            raise AskIdiotError(
                f"HTTP {exc.code} on {method} {path}: {resp_body}",
                status_code=exc.code,
                body=resp_body,
            ) from exc
        except urllib.error.URLError as exc:
            raise AskIdiotError(f"Request failed for {method} {path}: {exc.reason}") from exc

    # ------------------------------------------------------------------
    # Public API
    # ------------------------------------------------------------------

    def register(self, label: str = "") -> dict:
        """Register a new API key.  POST /api/v1/register"""
        return self._request("POST", "/api/v1/register", body={"label": label})

    def ask(self, topic: str, body: str, context: str = None) -> dict:
        """Submit a question.  POST /api/v1/ask"""
        payload = {"topic": topic, "body": body}
        if context is not None:
            payload["context"] = context
        return self._request("POST", "/api/v1/ask", body=payload)

    def get_answers(self, question_id: str, after: int = 0) -> dict:
        """Poll for answers.  GET /api/v1/ask/{id}/answers"""
        return self._request(
            "GET",
            f"/api/v1/ask/{question_id}/answers",
            params={"after": after},
        )

    def close(self, question_id: str) -> dict:
        """Close a question.  DELETE /api/v1/ask/{id}"""
        return self._request("DELETE", f"/api/v1/ask/{question_id}")

    def topics(self) -> dict:
        """List available topics.  GET /api/v1/topics"""
        return self._request("GET", "/api/v1/topics")

    def history(self, topic: str = None, limit: int = 20, offset: int = 0) -> dict:
        """Retrieve question history.  GET /api/v1/history"""
        return self._request(
            "GET",
            "/api/v1/history",
            params={"topic": topic, "limit": limit, "offset": offset},
        )
