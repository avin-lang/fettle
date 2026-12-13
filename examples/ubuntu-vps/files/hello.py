"""hello: a small WSGI app that counts its visits in PostgreSQL.

GET /        a greeting and the number of visits so far (each visit is a row)
GET /health  the database's answer to `SELECT version()`, as JSON
"""

import json
import os
import socket

import psycopg2

DATABASE_URL = os.environ["DATABASE_URL"]
GREETING = os.environ.get("HELLO_GREETING", "Hello")


def connect():
    return psycopg2.connect(DATABASE_URL)


with connect() as conn, conn.cursor() as cur:
    cur.execute(
        "CREATE TABLE IF NOT EXISTS visits ("
        " id bigserial PRIMARY KEY,"
        " at timestamptz NOT NULL DEFAULT now())"
    )


def respond(start_response, status, content_type, body):
    data = body.encode("utf-8")
    headers = [
        ("Content-Type", content_type),
        ("Content-Length", str(len(data))),
    ]
    start_response(status, headers)
    return [data]


TEXT = "text/plain; charset=utf-8"


def app(environ, start_response):
    route = environ.get("PATH_INFO", "/")
    if route == "/":
        with connect() as conn, conn.cursor() as cur:
            cur.execute("INSERT INTO visits DEFAULT VALUES")
            cur.execute("SELECT count(*) FROM visits")
            (count,) = cur.fetchone()
        host = socket.gethostname()
        text = f"{GREETING} from {host}: {count} visits so far.\n"
        return respond(start_response, "200 OK", TEXT, text)
    if route == "/health":
        with connect() as conn, conn.cursor() as cur:
            cur.execute("SELECT version()")
            (version,) = cur.fetchone()
        body = json.dumps({"database": "ok", "version": version}) + "\n"
        return respond(start_response, "200 OK", "application/json", body)
    return respond(start_response, "404 Not Found", TEXT, "not found\n")
