#!/usr/bin/env python3
"""Deterministic upstream stub for the Magpie/cabz parity harness.

Serves recorded-style JSON and SSE responses so the oracle and cabz can be
compared without touching a real vendor. Every request is appended to a
JSONL log (headers included) for upstream-request parity.

SECURITY: the harness only ever configures fake keys. Never point this stub
at a sandbox seeded with real credentials, and never commit its log.

Usage:
  python upstream_stub.py --fixtures DIR --log PATH [--port 0] [--host 127.0.0.1]

Prints "STUB_PORT=<port>" on stdout and flushes, then serves until killed.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import threading
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


LOG_LOCK = threading.Lock()
SEQ = 0


class Stub:
    def __init__(self, fixtures: str, log_path: str) -> None:
        self.fixtures = fixtures
        self.log_path = log_path
        with open(os.path.join(fixtures, "manifest.json"), "r", encoding="utf-8") as f:
            self.manifest = json.load(f)

    def rule_for(self, path: str) -> dict | None:
        best = None
        for rule in self.manifest.get("rules", []):
            prefix = rule.get("path_prefix", "")
            if path.startswith(prefix) and (best is None or len(prefix) > len(best["path_prefix"])):
                best = rule
        return best

    def read_fixture(self, name: str) -> bytes:
        with open(os.path.join(self.fixtures, name), "rb") as f:
            return f.read()


def read_chunked(rfile) -> bytes:
    chunks = []
    while True:
        line = rfile.readline(65536)
        if not line:
            break
        size_token = line.split(b";", 1)[0].strip()
        try:
            size = int(size_token, 16)
        except ValueError:
            break
        if size == 0:
            while True:
                trailer = rfile.readline(65536)
                if trailer in (b"\r\n", b"\n", b""):
                    break
            break
        chunk = rfile.read(size)
        chunks.append(chunk)
        rfile.read(2)  # CRLF
    return b"".join(chunks)


def parse_json(body: bytes):
    try:
        return json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None


def sse_error(protocol: str) -> bytes:
    if protocol == "anthropic":
        return (
            'event: error\n'
            'data: {"type":"error","error":{"type":"api_error","message":"stub: stream failed"}}\n\n'
        ).encode()
    if protocol == "responses":
        return (
            'event: response.failed\n'
            'data: {"type":"response.failed","response":{"id":"resp_stub_1","object":"response",'
            '"status":"failed","error":{"code":"api_error","message":"stub: stream failed"}}}\n\n'
        ).encode()
    if protocol == "gemini":
        return (
            'data: {"error":{"code":500,"message":"stub: stream failed","status":"INTERNAL"}}\n\n'
        ).encode()
    return (
        'data: {"error":{"message":"stub: stream failed","type":"api_error"}}\n\n'
    ).encode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "cabz-parity-stub"
    sys_version = ""

    def log_message(self, fmt, *args):  # silence default stderr logging
        pass

    def _log(self, entry: dict) -> None:
        global SEQ
        with LOG_LOCK:
            SEQ += 1
            entry["seq"] = SEQ
            with open(self.server.stub.log_path, "a", encoding="utf-8") as f:
                f.write(json.dumps(entry, ensure_ascii=False, sort_keys=True) + "\n")

    def _headers(self) -> dict:
        out = {}
        for name, value in self.headers.items():
            key = name.lower()
            if key in out:
                out[key] = out[key] + ", " + value
            else:
                out[key] = value
        return out

    def _handle(self) -> None:
        length = self.headers.get("Content-Length")
        if length is not None:
            try:
                body = self.rfile.read(int(length))
            except ValueError:
                body = b""
        elif "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            body = read_chunked(self.rfile)
        else:
            body = b""

        split = urllib.parse.urlsplit(self.path)
        path = split.path
        query = urllib.parse.parse_qs(split.query, keep_blank_values=True)
        payload = parse_json(body)
        model = ""
        if isinstance(payload, dict):
            value = payload.get("model")
            if isinstance(value, str):
                model = value

        rule = self.server.stub.rule_for(path)
        fixture = None
        status = 200
        content_type = "application/json"
        stream = False
        error = None

        if "stub-429" in model:
            status = 429
            fixture = self.server.stub.read_fixture("error_429.json")
            error = "stub-429"
        elif "stub-500" in model:
            status = 500
            fixture = self.server.stub.read_fixture("error_500.json")
            error = "stub-500"
        elif "stub-sse-error" in model:
            stream = True
            content_type = "text/event-stream"
            if path.startswith("/v1/messages"):
                fixture = sse_error("anthropic")
            elif path.startswith("/v1/responses"):
                fixture = sse_error("responses")
            elif path.startswith("/v1beta/models/"):
                fixture = sse_error("gemini")
            else:
                fixture = sse_error("chat")
            error = "stub-sse-error"
        elif rule is not None:
            wants_stream = bool(isinstance(payload, dict) and payload.get("stream") is True)
            if any(token in path for token in rule.get("sse_path_contains", [])):
                wants_stream = True
            for key, value in (rule.get("sse_query") or {}).items():
                if value in query.get(key, []):
                    wants_stream = True
            if wants_stream and rule.get("sse"):
                stream = True
                fixture = self.server.stub.read_fixture(rule["sse"])
                content_type = rule.get("sse_content_type", "text/event-stream")
            else:
                fixture = self.server.stub.read_fixture(rule["json"])
                content_type = rule.get("json_content_type", "application/json")

        entry = {
            "method": self.command,
            "path": path,
            "query": {k: v for k, v in sorted(query.items())},
            "headers": self._headers(),
            "body": body.decode("utf-8", "replace") if len(body) <= 2 * 1024 * 1024 else "",
            "body_bytes": len(body),
            "model": model,
            "rule": rule.get("name") if rule else None,
            "status": status,
            "stream": stream,
            "error": error,
        }
        self._log(entry)

        if fixture is None:
            payload = {
                "error": {
                    "message": f"stub: no fixture for {self.command} {path}",
                    "type": "invalid_request_error",
                }
            }
            data = json.dumps(payload, separators=(",", ":")).encode()
            self._respond(404, "application/json", data)
            return
        self._respond(status, content_type, fixture)

    def _respond(self, status: int, content_type: str, data: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        if status == 429:
            self.send_header("Retry-After", "1")
        self.end_headers()
        try:
            self.wfile.write(data)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True

    def do_GET(self):
        self._handle()

    def do_POST(self):
        self._handle()

    def do_PUT(self):
        self._handle()

    def do_DELETE(self):
        self._handle()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--fixtures", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--ready-file", default="")
    args = parser.parse_args()

    fixtures = os.path.abspath(args.fixtures)
    log_path = os.path.abspath(args.log)
    open(log_path, "ab").close()

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    server.daemon_threads = True
    server.stub = Stub(fixtures, log_path)  # type: ignore[attr-defined]
    port = server.server_address[1]
    line = f"STUB_PORT={port}"
    print(line, flush=True)
    if args.ready_file:
        with open(args.ready_file, "w", encoding="utf-8") as f:
            f.write(line + "\n")
    try:
        server.serve_forever(poll_interval=0.1)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
