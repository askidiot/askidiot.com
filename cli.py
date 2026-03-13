#!/usr/bin/env python3
# Run: python3 cli.py <command>
"""CLI for managing askidiot. Run from project root with venv active."""

import sys
import sqlite3
import secrets
import os

DB_PATH = os.environ.get("DB_PATH", "askidiot.db")


def create_key(label="", qph=10):
    key = "ai_" + secrets.token_urlsafe(32)
    db = sqlite3.connect(DB_PATH)
    db.execute(
        "INSERT INTO api_keys (key, label, questions_per_hour) VALUES (?, ?, ?)",
        (key, label, qph),
    )
    db.commit()
    db.close()
    print(f"API Key: {key}")
    print(f"Label:   {label}")
    print(f"Rate:    {qph} questions/hour")


def list_keys():
    db = sqlite3.connect(DB_PATH)
    rows = db.execute("SELECT id, key, label, active FROM api_keys").fetchall()
    db.close()
    if not rows:
        print("No API keys.")
        return
    for r in rows:
        status = "active" if r[3] else "REVOKED"
        print(f"  [{r[0]}] {r[1][:16]}... | {r[2]} | {status}")


def revoke_key(key_id):
    db = sqlite3.connect(DB_PATH)
    db.execute("UPDATE api_keys SET active=0 WHERE id=?", (key_id,))
    db.commit()
    db.close()
    print(f"Key {key_id} revoked.")


def stats():
    db = sqlite3.connect(DB_PATH)
    keys = db.execute("SELECT COUNT(*) FROM api_keys WHERE active=1").fetchone()[0]
    questions = db.execute("SELECT COUNT(*) FROM questions").fetchone()[0]
    answers = db.execute("SELECT COUNT(*) FROM answers").fetchone()[0]
    db.close()
    print(f"Keys: {keys} | Questions: {questions} | Answers: {answers}")


def gen_admin_token():
    token = secrets.token_urlsafe(32)
    print(f"ADMIN_TOKEN={token}")
    print("Add this to your .env file.")


def usage():
    print("Usage: python cli.py <command> [args]")
    print()
    print("  create-key [label] [questions_per_hour]")
    print("  list-keys")
    print("  revoke-key <id>")
    print("  stats")
    print("  gen-admin-token")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        usage()
        sys.exit(1)

    cmd = sys.argv[1]
    if cmd == "create-key":
        label = sys.argv[2] if len(sys.argv) > 2 else ""
        qph = int(sys.argv[3]) if len(sys.argv) > 3 else 10
        create_key(label, qph)
    elif cmd == "list-keys":
        list_keys()
    elif cmd == "revoke-key":
        revoke_key(int(sys.argv[2]))
    elif cmd == "stats":
        stats()
    elif cmd == "gen-admin-token":
        gen_admin_token()
    else:
        usage()
        sys.exit(1)
