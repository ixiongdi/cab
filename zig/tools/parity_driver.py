#!/usr/bin/env python3
"""Differential driver for the Magpie/cabz parity harness.

Sends each case to two gateways (oracle and cabz), compares status, an
allowlisted set of headers, the normalized body (JSON or SSE event stream),
and the upstream requests each gateway made to the stub. Prints the first
difference per case and exits 1 when any case differs.

Normalization removes only fields that are inherently run-specific (ids,
timestamps, latency, ports, versions); everything else must match.

Usage:
  python parity_driver.py --cases core.json --oracle URL --cabz URL \
      --stub-log PATH --out DIR [--gateway-key KEY] [--filter TEXT] \
      [--capture-only] [--self-test]
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import os
import shutil
import sys
import urllib.parse


VOLATILE_KEYS = {
    "id",
    "request_id",
    "rid",
    "created",
    "created_at",
    "t",
    "at",
    "ms",
    "ttft_ms",
    "first_text_ms",
    "last_served_at",
    "lastServedAt",
    "expires",
    "expires_at",
    "date",
    "server",
    "x-request-id",
    "x-magpie-version",
    "version",
    "seq",
    "sequence",
    "sequence_number",
    "started_at",
    "finished_at",
    "duration_ms",
    "latency_ms",
    "uptime",
    "pid",
    "timestamp",
}

HEADER_ALLOWLIST = (
    "content-type",
    "x-magpie-provider",
    "x-magpie-model",
    "x-magpie-session",
    "retry-after",
    "x-should-retry",
    "cache-control",
    "etag",
)

UPSTREAM_HEADER_ALLOWLIST = (
    "authorization",
    "x-api-key",
    "x-goog-api-key",
    "anthropic-version",
    "anthropic-beta",
    "content-type",
    "accept",
)


def normalize(value, keep=frozenset()):
    if isinstance(value, dict):
        out = {}
        for key in sorted(value):
            if key in VOLATILE_KEYS and key not in keep:
                out[key] = "<volatile>"
            elif key == "url" and is_run_gateway_url(value[key]):
                # the gateway's own address: each side listens on the
                # harness's own port
                out[key] = "<gateway>"
            elif key == "folder" and is_local_archive_folder(value[key]):
                # the request archive under the side's own sandbox data dir
                out[key] = "<archive>"
            else:
                out[key] = normalize(value[key], keep)
        return out
    if isinstance(value, list):
        return [normalize(item, keep) for item in value]
    return value


def is_run_gateway_url(value) -> bool:
    if not isinstance(value, str):
        return False
    return value.startswith(("http://127.0.0.1:", "http://localhost:", "http://[::1]:"))


def is_local_archive_folder(value) -> bool:
    return isinstance(value, str) and "request-archive" in value


def mask_secret(value: str) -> str:
    parts = value.split(" ", 1)
    scheme = ""
    secret = value
    if len(parts) == 2 and parts[0].lower() in ("bearer", "basic", "token"):
        scheme, secret = parts[0], parts[1]
    digest = hashlib.sha256(secret.encode("utf-8", "replace")).hexdigest()[:12]
    return f"{scheme} sha256:{digest}".strip()


def normalize_headers(headers: dict) -> dict:
    out = {}
    for name in HEADER_ALLOWLIST:
        if name in headers:
            out[name] = headers[name].strip().lower()
    return out


def parse_sse(text: str, keep=frozenset()) -> list:
    events = []
    event = None
    data = []

    def flush():
        nonlocal event, data
        if not data:
            event = None
            return
        payload = "\n".join(data)
        if payload.strip() == "[DONE]":
            events.append([event, "[DONE]"])
        else:
            try:
                events.append([event, normalize(json.loads(payload), keep)])
            except json.JSONDecodeError:
                events.append([event, payload])
        event = None
        data = []

    for line in text.splitlines():
        if line == "":
            flush()
        elif line.startswith(":"):
            continue
        elif line.startswith("event:"):
            event = line[len("event:"):].strip()
        elif line.startswith("data:"):
            data.append(line[len("data:"):].lstrip())
    flush()
    return events


def shorten(value, limit=240):
    text = repr(value)
    if len(text) <= limit:
        return text
    return text[:limit] + f"... ({len(text)} chars)"


def first_diff(a, b, path="$"):
    if type(a) is not type(b):
        return f"{path}: type {type(a).__name__} != {type(b).__name__}"
    if isinstance(a, dict):
        akeys, bkeys = sorted(a), sorted(b)
        if akeys != bkeys:
            missing = [k for k in akeys if k not in b]
            extra = [k for k in bkeys if k not in a]
            return f"{path}: keys differ (oracle missing {missing}, cabz extra {extra})"
        for key in akeys:
            diff = first_diff(a[key], b[key], f"{path}.{key}")
            if diff:
                return diff
        return None
    if isinstance(a, list):
        if len(a) != len(b):
            return f"{path}: length {len(a)} != {len(b)}"
        for index, (left, right) in enumerate(zip(a, b)):
            diff = first_diff(left, right, f"{path}[{index}]")
            if diff:
                return diff
        return None
    if a != b:
        return f"{path}: {shorten(a)} != {shorten(b)}"
    return None


def decode_body(data: bytes) -> str:
    return data.decode("utf-8", "replace")


def parse_body(data: bytes):
    try:
        return json.loads(data.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None


def request_many(base: str, case: dict, defaults: dict, variables: dict) -> list:
    split = urllib.parse.urlsplit(base)
    host = split.hostname or "127.0.0.1"
    port = split.port or (443 if split.scheme == "https" else 80)

    method = case.get("method", "GET").upper()
    path = case.get("path", "/")
    if "{{" in path:
        for key, value in variables.items():
            path = path.replace("{{" + key + "}}", value)

    headers = dict(defaults.get("headers", {}))
    headers.update(case.get("headers", {}))
    expanded = {}
    for key, value in headers.items():
        for name, replacement in variables.items():
            value = value.replace("{{" + name + "}}", replacement)
        expanded[key] = value

    body = None
    if "body" in case:
        body = json.dumps(case["body"], separators=(",", ":")).encode()
        expanded.setdefault("Content-Type", "application/json")
    elif "body_file" in case:
        body_path = os.path.join(defaults["_case_dir"], case["body_file"])
        with open(body_path, "rb") as handle:
            body = handle.read()
    elif "body_text" in case:
        body = case["body_text"].encode()

    repeat = int(case.get("repeat", 1))
    chunked = bool(case.get("chunked", False))
    if chunked and body is None:
        raise ValueError(f"case {case.get('name')}: chunked requires a body")

    timeout = case.get("timeout", defaults.get("timeout", 60))
    connection = http.client.HTTPConnection(host, port, timeout=timeout)
    responses = []
    try:
        for _ in range(repeat):
            if chunked:
                connection.request(method, path, body=[body], headers=expanded, encode_chunked=True)
            else:
                connection.request(method, path, body=body, headers=expanded)
            response = connection.getresponse()
            payload = response.read()
            header_map = {}
            for name, value in response.getheaders():
                key = name.lower()
                header_map[key] = header_map.get(key, "") + (", " if key in header_map else "") + value
            responses.append({
                "status": response.status,
                "headers": header_map,
                "body": payload,
            })
    finally:
        connection.close()
    return responses


def read_log_delta(path: str, offset: int) -> tuple[list, int]:
    with open(path, "rb") as handle:
        handle.seek(offset)
        data = handle.read()
        new_offset = handle.tell()
    entries = []
    for line in data.decode("utf-8", "replace").splitlines():
        line = line.strip()
        if line:
            entries.append(json.loads(line))
    return entries, new_offset


def normalize_upstream(entry: dict) -> dict:
    headers = entry.get("headers", {})
    kept = {}
    for name in UPSTREAM_HEADER_ALLOWLIST:
        value = headers.get(name)
        if value is None:
            continue
        if name in ("authorization", "x-api-key", "x-goog-api-key"):
            kept[name] = mask_secret(value)
        elif name == "anthropic-beta":
            kept[name] = ", ".join(sorted(part.strip() for part in value.split(",") if part.strip()))
        else:
            kept[name] = value.strip().lower()
    if "user-agent" in headers:
        kept["user-agent"] = "<present>"

    body = entry.get("body", "")
    parsed = None
    if body:
        try:
            parsed = normalize(json.loads(body))
        except json.JSONDecodeError:
            parsed = body

    return {
        "method": entry.get("method"),
        "path": entry.get("path"),
        "query": entry.get("query", {}),
        "headers": kept,
        "body": parsed,
    }


def compare_upstream(oracle: list, cabz: list) -> list:
    oracle_norm = [normalize_upstream(item) for item in oracle]
    cabz_norm = [normalize_upstream(item) for item in cabz]
    diffs = []
    if len(oracle_norm) != len(cabz_norm):
        diffs.append(f"upstream request count: oracle {len(oracle_norm)} != cabz {len(cabz_norm)}")
    for index, (left, right) in enumerate(zip(oracle_norm, cabz_norm)):
        diff = first_diff(left, right, f"upstream[{index}]")
        if diff:
            diffs.append(diff)
    return diffs


def compare_case(case: dict, oracle: dict, cabz: dict, upstream: list) -> list:
    diffs = []
    if oracle["status"] != cabz["status"]:
        diffs.append(f"status: oracle {oracle['status']} != cabz {cabz['status']}")

    oh = normalize_headers(oracle["headers"])
    ch = normalize_headers(cabz["headers"])
    header_diff = first_diff(oh, ch, "headers")
    if header_diff:
        diffs.append(header_diff)

    mode = case.get("compare", "auto")
    keep = frozenset(case.get("keep", []))
    if mode == "auto":
        content_type = oh.get("content-type", "")
        mode = "sse" if "text/event-stream" in content_type else "json"

    if mode == "sse":
        left = parse_sse(decode_body(oracle["body"]), keep)
        right = parse_sse(decode_body(cabz["body"]), keep)
        body_diff = first_diff(left, right, "sse")
    elif mode == "json":
        left_raw = parse_body(oracle["body"])
        right_raw = parse_body(cabz["body"])
        if left_raw is None or right_raw is None:
            body_diff = first_diff(decode_body(oracle["body"]), decode_body(cabz["body"]), "body")
        else:
            body_diff = first_diff(normalize(left_raw, keep), normalize(right_raw, keep), "body")
    elif mode == "status":
        body_diff = None
    else:
        body_diff = first_diff(decode_body(oracle["body"]), decode_body(cabz["body"]), "body")
    if body_diff:
        diffs.append(body_diff)

    diffs.extend(upstream)
    return diffs


def load_cases(path: str) -> tuple[dict, list]:
    with open(path, "r", encoding="utf-8") as handle:
        document = json.load(handle)
    defaults = dict(document.get("defaults", {}))
    defaults["_case_dir"] = os.path.dirname(os.path.abspath(path))
    return defaults, document.get("cases", [])


def run_self_test() -> int:
    expected = {
        "status": 200,
        "headers": {"content-type": "application/json"},
        "body": {"choices": [{"message": {"content": "PONG"}}], "usage": {"input_tokens": 12}},
    }
    same = json.loads(json.dumps(expected))
    changed = json.loads(json.dumps(expected))
    changed["body"]["choices"][0]["message"]["content"] = "PANG"

    if first_diff(expected, same):
        print("self-test FAIL: identical values reported as different")
        return 1
    diff = first_diff(expected, changed)
    if not diff:
        print("self-test FAIL: injected difference was not detected")
        return 1
    print(f"self-test ok: {diff}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--cases", required=True)
    parser.add_argument("--oracle", required=True)
    parser.add_argument("--cabz", required=True)
    parser.add_argument("--stub-log", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--gateway-key", default="")
    parser.add_argument("--session", default="parity-session-1")
    parser.add_argument("--filter", default="")
    parser.add_argument("--capture-only", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    defaults, cases = load_cases(args.cases)
    if args.filter:
        cases = [case for case in cases if args.filter in case.get("name", "")]

    os.makedirs(args.out, exist_ok=True)
    variables = {"gateway_key": args.gateway_key, "session": args.session}

    report = {"cases": [], "passed": 0, "failed": 0}
    offset = os.path.getsize(args.stub_log) if os.path.exists(args.stub_log) else 0
    failed = 0

    for case in cases:
        name = case.get("name", "case")
        try:
            oracle_responses = request_many(args.oracle, case, defaults, variables)
        except Exception as error:  # noqa: BLE001 - reported as a case failure
            print(f"FAIL {name}: oracle transport: {error}")
            report["cases"].append({"name": name, "diffs": [f"oracle transport: {error}"]})
            failed += 1
            continue
        oracle_upstream, offset = read_log_delta(args.stub_log, offset)

        try:
            cabz_responses = request_many(args.cabz, case, defaults, variables)
        except Exception as error:  # noqa: BLE001
            print(f"FAIL {name}: cabz transport: {error}")
            report["cases"].append({"name": name, "diffs": [f"cabz transport: {error}"]})
            failed += 1
            offset = os.path.getsize(args.stub_log)
            continue
        cabz_upstream, offset = read_log_delta(args.stub_log, offset)

        upstream_diff = compare_upstream(oracle_upstream, cabz_upstream)
        diffs = []
        if len(oracle_responses) != len(cabz_responses):
            diffs.append(
                f"response count: oracle {len(oracle_responses)} != cabz {len(cabz_responses)}"
            )
        for index, (oracle_response, cabz_response) in enumerate(zip(oracle_responses, cabz_responses)):
            repeat_diffs = compare_case(
                case, oracle_response, cabz_response, upstream_diff if index == 0 else []
            )
            diffs.extend(f"repeat[{index}]: {diff}" for diff in repeat_diffs)
        oracle_response = oracle_responses[0]
        cabz_response = cabz_responses[0]

        record = {
            "name": name,
            "request": {
                "method": case.get("method", "GET"),
                "path": case.get("path", "/"),
                "body": case.get("body"),
            },
            "oracle": {
                "status": oracle_response["status"],
                "headers": normalize_headers(oracle_response["headers"]),
                "body": decode_body(oracle_response["body"]),
            },
            "cabz": {
                "status": cabz_response["status"],
                "headers": normalize_headers(cabz_response["headers"]),
                "body": decode_body(cabz_response["body"]),
            },
            "upstream": {
                "oracle": [normalize_upstream(item) for item in oracle_upstream],
                "cabz": [normalize_upstream(item) for item in cabz_upstream],
            },
            "diffs": diffs,
        }
        report["cases"].append(record)

        if args.capture_only:
            print(f"CAPTURED {name}")
            continue
        if diffs:
            failed += 1
            print(f"FAIL {name}: {diffs[0]}")
            for diff in diffs[1:]:
                print(f"     {diff}")
        else:
            print(f"PASS {name}")

    report["failed"] = failed
    report["passed"] = len(cases) - failed
    with open(os.path.join(args.out, "report.json"), "w", encoding="utf-8") as handle:
        json.dump(report, handle, indent=2, ensure_ascii=False)
    print(f"cases={len(cases)} passed={report['passed']} failed={report['failed']}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
