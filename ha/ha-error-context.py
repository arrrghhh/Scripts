#!/usr/bin/env python3
"""ha-error-context — read-only evidence dump for a Home Assistant error notification.

Home Assistant's automation/script failures reach a phone as a one-line summary,
but the evidence behind them (full traceback, failing trace step, exact service
call data, timestamps, context id) stays on the HA instance. This tool pulls that
evidence out and prints it in one agent-readable report.

It is strictly read-only:
  * REST: GET /api/config, GET /api/logbook/<ts>
  * WebSocket: system_log/list, trace/list, trace/get, persistent_notification/get
No service calls, no state writes, no file writes (except --out).

The durable copy of a failure is written by the host-side watchdog, which logs
the full system_log event (message + traceback) with logbook.log on every alert;
those entries live in the recorder DB for purge_keep_days (10 by default) and are
reported first as CAPTURED FAILURES.

Typical use, from a workstation:

    ssh summitserver 'python3 ~/Scripts/ha/ha-error-context.py --since 6h'
    ssh nas 'python3 ~/Scripts/ha/ha-error-context.py \
        --notification "fireplace_on: Error executing script. Invalid data for call_service at pos 2: ..."'

The token is read from ~/.config/opencode/secrets/ha-<hostname>-token by default
(mode 600, same file used for API calls on the node) and is never printed.
"""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import gzip
import json
import os
import re
import socket
import ssl
import struct
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from zoneinfo import ZoneInfo

UTC = dt.timezone.utc
SECRET_KEY_RE = re.compile(r"(pass(word|wd)?|secret|token|api[_-]?key|webhook|bearer)", re.I)
SECRET_VALUE_RE = re.compile(r"(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}", re.I)
TS_LOG_RE = re.compile(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})(\.\d+)?")
DEFAULT_LOG = "~/.homeassistant/home-assistant.log"
DEFAULT_TOKEN_DIR = "~/.config/opencode/secrets"
CAPTURE_NAME = "Automation failure detail"
CAPTURE_MAX_AGE = dt.timedelta(days=10)  # recorder purge_keep_days default


# --------------------------------------------------------------------------- #
# WebSocket client (stdlib only: no websockets/aiohttp on the HA hosts)
# --------------------------------------------------------------------------- #
class WebSocketClient:
    def __init__(self, url: str, timeout: float = 20) -> None:
        u = urllib.parse.urlparse(url)
        port = u.port or (443 if u.scheme in ("wss", "https") else 80)
        self.sock = socket.create_connection((u.hostname, port), timeout=timeout)
        if u.scheme in ("wss", "https"):
            self.sock = ssl.create_default_context().wrap_socket(
                self.sock, server_hostname=u.hostname
            )
        key = base64.b64encode(os.urandom(16)).decode()
        path = u.path or "/api/websocket"
        request = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {u.hostname}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(request.encode())
        header = b""
        while b"\r\n\r\n" not in header:
            chunk = self.sock.recv(1)
            if not chunk:
                raise ConnectionError("connection closed during handshake")
            header += chunk
        status = header.split(b"\r\n", 1)[0].decode(errors="replace")
        if " 101 " not in status:
            raise ConnectionError(f"WebSocket handshake failed: {status}")
        self._buf = b""
        self._id = 0

    def _recv_exact(self, n: int) -> bytes:
        while len(self._buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("WebSocket closed by peer")
            self._buf += chunk
        out, self._buf = self._buf[:n], self._buf[n:]
        return out

    def _send_frame(self, payload: bytes | str, opcode: int = 0x1) -> None:
        if isinstance(payload, str):
            payload = payload.encode()
        n = len(payload)
        header = bytearray([0x80 | opcode])
        if n < 126:
            header.append(0x80 | n)
        elif n < 65536:
            header.append(0x80 | 126)
            header += struct.pack("!H", n)
        else:
            header.append(0x80 | 127)
            header += struct.pack("!Q", n)
        mask = os.urandom(4)
        header += mask
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self.sock.sendall(bytes(header) + masked)

    def _recv_frame(self) -> tuple[bool, int, bytes]:
        b1, b2 = self._recv_exact(2)
        fin, opcode = bool(b1 & 0x80), b1 & 0x0F
        masked, length = bool(b2 & 0x80), b2 & 0x7F
        if length == 126:
            length = struct.unpack("!H", self._recv_exact(2))[0]
        elif length == 127:
            length = struct.unpack("!Q", self._recv_exact(8))[0]
        mask = self._recv_exact(4) if masked else None
        data = self._recv_exact(length)
        if mask:
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
        return fin, opcode, data

    def _recv_message(self) -> str:
        parts: list[bytes] = []
        while True:
            fin, opcode, data = self._recv_frame()
            if opcode == 0x9:  # ping
                self._send_frame(data, 0xA)
                continue
            if opcode == 0x8:
                raise ConnectionError("WebSocket closed by peer")
            parts.append(data)
            if fin:
                return b"".join(parts).decode()

    def send(self, obj: dict) -> None:
        self._send_frame(json.dumps(obj))

    def call(self, msg_type: str, **params) -> object:
        self._id += 1
        msg_id = self._id
        self.send({"id": msg_id, "type": msg_type, **params})
        while True:
            msg = json.loads(self._recv_message())
            if msg.get("id") != msg_id or msg.get("type") != "result":
                continue
            if not msg.get("success", True):
                raise RuntimeError(
                    f"{msg_type} failed: {json.dumps(msg.get('error'))}"
                )
            return msg.get("result")

    def auth(self, token: str) -> None:
        while True:
            msg = json.loads(self._recv_message())
            kind = msg.get("type")
            if kind == "auth_required":
                self.send({"type": "auth", "access_token": token})
            elif kind == "auth_ok":
                return
            elif kind == "auth_invalid":
                raise RuntimeError(f"authentication failed: {msg.get('message')}")
            else:
                raise RuntimeError(f"unexpected message before auth: {kind}")


class Api:
    def __init__(self, base_url: str, token: str) -> None:
        self.base = base_url.rstrip("/")
        self.token = token
        self.ws: WebSocketClient | None = None

    def get(self, path: str, timeout: float = 20) -> object:
        req = urllib.request.Request(
            self.base + path,
            headers={"Authorization": f"Bearer {self.token}"},
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read()
        return json.loads(body) if body else None

    def ws_call(self, msg_type: str, **params) -> object:
        if self.ws is None:
            scheme = "wss" if self.base.startswith("https") else "ws"
            host = urllib.parse.urlparse(self.base).netloc
            self.ws = WebSocketClient(f"{scheme}://{host}/api/websocket")
            self.ws.auth(self.token)
        return self.ws.call(msg_type, **params)

    def close(self) -> None:
        if self.ws is not None:
            try:
                self.ws.sock.close()
            finally:
                self.ws = None


# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #
def parse_duration(value: str) -> dt.timedelta:
    m = re.fullmatch(r"\s*(-?\d+(?:\.\d+)?)\s*([smhdw])\s*", value, re.I)
    if not m:
        raise argparse.ArgumentTypeError(f"bad duration: {value!r} (use 30m, 6h, 2d)")
    n, unit = float(m.group(1)), m.group(2).lower()
    return dt.timedelta(**{{"s": "seconds", "m": "minutes", "h": "hours", "d": "days", "w": "weeks"}[unit]: n})


def parse_time(value: str, now: dt.datetime, tz: ZoneInfo) -> dt.datetime:
    text = value.strip().lower()
    if text in ("now", ""):
        return now
    if text == "today":
        local = now.astimezone(tz)
        return local.replace(hour=0, minute=0, second=0, microsecond=0).astimezone(UTC)
    if re.fullmatch(r"-?\d+(?:\.\d+)?[smhdw]", text):
        # "-6h" and "6h" both mean six hours ago
        return now - parse_duration(text.lstrip("-"))
    try:
        parsed = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError as err:
        raise SystemExit(f"error: cannot parse time {value!r}: {err}") from err
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=tz)
    return parsed.astimezone(UTC)


def iso(value: dt.datetime) -> str:
    return value.astimezone(UTC).isoformat()


def to_dt(value) -> dt.datetime | None:
    """Accept epoch numbers (system_log) and ISO strings (trace summaries)."""
    if value is None or value == "":
        return None
    if isinstance(value, (int, float)):
        return dt.datetime.fromtimestamp(float(value), UTC)
    if isinstance(value, dt.datetime):
        return value if value.tzinfo else value.replace(tzinfo=UTC)
    text = str(value).strip().replace("Z", "+00:00")
    parsed = dt.datetime.fromisoformat(text)
    return parsed.astimezone(UTC) if parsed.tzinfo else parsed.replace(tzinfo=UTC)


def redact(value, depth: int = 0):
    """Drop secret-looking values from trace/config snapshots."""
    if depth > 8:
        return "…"
    if isinstance(value, dict):
        out = {}
        for k, v in value.items():
            if isinstance(k, str) and SECRET_KEY_RE.search(k) and not isinstance(v, (dict, list)):
                out[k] = "***redacted***"
            else:
                out[k] = redact(v, depth + 1)
        return out
    if isinstance(value, list):
        return [redact(v, depth + 1) for v in value]
    if isinstance(value, str):
        return SECRET_VALUE_RE.sub(r"\1***redacted***", value)
    return value


def truncate(text: str, limit: int) -> str:
    text = text.strip()
    if len(text) <= limit:
        return text
    return text[: limit - 1].rstrip() + "…"


def resolve_config_path(config, path: str):
    """Walk an automation/script config using a trace path like 'action/2/1'."""
    node = config
    for part in path.split("/"):
        if isinstance(node, dict):
            if part in node:
                node = node[part]
            elif part.isdigit() and int(part) in node:
                node = node[int(part)]
            else:
                return None
        elif isinstance(node, list) and part.isdigit():
            idx = int(part)
            if idx >= len(node):
                return None
            node = node[idx]
        else:
            return None
    return node


def trace_step_errors(trace: dict) -> list[tuple[str, str]]:
    """Errors attached to a trace *step* (not to trigger/step variables)."""
    found: list[tuple[str, str]] = []
    for path, elements in (trace or {}).items():
        for element in elements or []:
            if not isinstance(element, dict):
                continue
            if isinstance(element.get("error"), str) and element["error"].strip():
                found.append((str(path), element["error"].strip()))
            result = element.get("result")
            if isinstance(result, dict):
                for key in ("error", "exception"):
                    value = result.get(key)
                    if isinstance(value, str) and value.strip():
                        found.append((str(path), value.strip()))
            for msg in element.get("template_errors") or []:
                if isinstance(msg, str) and msg.strip():
                    found.append((str(path), "template error: " + msg.strip()))
    return found


# --------------------------------------------------------------------------- #
# Collectors
# --------------------------------------------------------------------------- #
def collect_config(api: Api) -> dict:
    try:
        cfg = api.get("/api/config")
    except (urllib.error.URLError, TimeoutError, ValueError) as err:
        raise SystemExit(f"error: cannot reach HA at {api.base}: {err}") from err
    return {
        "version": cfg.get("version"),
        "state": cfg.get("state"),
        "time_zone": cfg.get("time_zone", "UTC"),
    }


def collect_system_log(api: Api) -> list[dict]:
    """In-memory system_log (max_entries, 50 by default). Full tracebacks live here."""
    entries = []
    for raw in api.ws_call("system_log/list") or []:
        entries.append(
            {
                "timestamp": to_dt(raw.get("timestamp")),
                "first_occurred": to_dt(raw.get("first_occurred")),
                "level": raw.get("level"),
                "name": raw.get("name"),
                "count": raw.get("count"),
                "messages": list(raw.get("message") or []),
                "exception": raw.get("exception") or "",
                "source": raw.get("source"),
            }
        )
    return entries


def system_log_matches(
    entries: list[dict],
    since: dt.datetime,
    until: dt.datetime,
    keywords: list[str],
    item: str | None,
) -> list[dict]:
    out = []
    for e in entries:
        ts, first = e["timestamp"], e["first_occurred"]
        if not ((ts and since <= ts <= until) or (first and since <= first <= until)):
            continue
        if item and not (e["name"] or "").endswith(f".{item}"):
            continue
        blob = "\n".join([e["name"] or "", *e["messages"], e["exception"]])
        if keywords:
            low = blob.lower()
            if not any(k in low for k in keywords):
                continue
        out.append(e)
    out.sort(key=lambda e: e["timestamp"] or dt.datetime.min.replace(tzinfo=UTC), reverse=True)
    return out


def collect_traces(
    api: Api,
    domains: list[str],
    item: str | None,
    since: dt.datetime,
    until: dt.datetime,
    keywords: list[str],
    limit: int,
) -> list[dict]:
    """Trace summaries in the window, with the full trace for failures."""
    summaries = []
    for domain in domains:
        params = {"domain": domain}
        if item:
            params["item_id"] = item
        for t in api.ws_call("trace/list", **params) or []:
            start = to_dt((t.get("timestamp") or {}).get("start"))
            if start is None or not (since <= start <= until):
                continue
            summaries.append({"domain": domain, "summary": t, "start": start})

    # Errors always worth showing; otherwise cap the noise.
    errored = [s for s in summaries if (s["summary"].get("error") or "").strip()]
    plain = [s for s in summaries if not (s["summary"].get("error") or "").strip()]
    plain.sort(key=lambda s: s["start"], reverse=True)
    selected = errored + plain[: max(0, limit - len(errored))]

    results = []
    for s in selected:
        summary = s["summary"]
        try:
            run = api.ws_call(
                "trace/get",
                domain=s["domain"],
                item_id=summary["item_id"],
                run_id=summary["run_id"],
            )
        except RuntimeError as err:
            # Evicted between trace/list and trace/get (common on busy items).
            print(
                f"warning: could not fetch {s['domain']}.{summary['item_id']} "
                f"run {summary['run_id']}: {err}",
                file=sys.stderr,
            )
            continue
        errors = trace_step_errors(run.get("trace") or {})
        failed = (
            bool(errors)
            or bool(str(run.get("error") or "").strip())
            or run.get("script_execution") == "error"
        )
        if keywords and not failed:
            blob = "\n".join(
                [json.dumps(run.get("trigger"), default=str), str(run.get("script_execution"))]
            ).lower()
            if not any(k in blob for k in keywords):
                continue
        results.append(
            {
                "domain": s["domain"],
                "item_id": summary["item_id"],
                "run_id": summary["run_id"],
                "failed": failed,
                "state": run.get("state"),
                "script_execution": run.get("script_execution"),
                "start": to_dt((run.get("timestamp") or {}).get("start")),
                "finish": to_dt((run.get("timestamp") or {}).get("finish")),
                "trigger": run.get("trigger"),
                "error": run.get("error"),
                "last_step": run.get("last_step"),
                "context": run.get("context"),
                "errors": [
                    {
                        "path": p,
                        "error": err,
                        "step_config": redact(
                            truncate_config(
                                resolve_config_path(run.get("config"), re.sub(r"\[\d+\]", "", p))
                            )
                        ),
                    }
                    for p, err in errors
                ],
            }
        )
    results.sort(key=lambda r: r["start"] or dt.datetime.min.replace(tzinfo=UTC), reverse=True)
    return results


def truncate_config(cfg, limit: int = 1400):
    if cfg is None:
        return None
    text = json.dumps(cfg, default=str, indent=2)
    if len(text) <= limit:
        return cfg
    return text[:limit] + "…"


def log_candidates(path: str) -> list[Path]:
    base = Path(path).expanduser()
    out = []
    for candidate in (
        base,
        base.with_name(base.name + ".1"),
        base.with_name(base.name + ".2"),
        base.with_name(base.name + ".1.gz"),
        base.with_name(base.name + ".2.gz"),
    ):
        if candidate.exists():
            out.append(candidate)
    return out


def read_log(path: Path) -> str:
    if path.suffix == ".gz":
        with gzip.open(path, "rt", errors="replace") as fh:
            return fh.read()
    return path.read_text(errors="replace")


def parse_log_blocks(path: Path, tz: ZoneInfo) -> list[dict]:
    blocks: list[dict] = []
    current = None
    for line in read_log(path).splitlines():
        m = TS_LOG_RE.match(line)
        if m:
            if current:
                blocks.append(current)
            stamp = dt.datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S")
            current = {
                "when": stamp.replace(tzinfo=tz).astimezone(UTC),
                "file": str(path),
                "lines": [line],
            }
        elif current:
            current["lines"].append(line)
    if current:
        blocks.append(current)
    return blocks


def collect_log_blocks(
    log_path: str,
    tz: ZoneInfo,
    since: dt.datetime,
    until: dt.datetime,
    keywords: list[str],
    item: str | None,
    limit: int,
) -> list[dict]:
    blocks: list[dict] = []
    for path in log_candidates(log_path):
        for block in parse_log_blocks(path, tz):
            if not (since <= block["when"] <= until):
                continue
            text = "\n".join(block["lines"])
            if item:
                if not re.search(rf"\[(?:[\w.]*\.)?{re.escape(item)}\]", text):
                    continue
            elif keywords:
                low = text.lower()
                if not any(k in low for k in keywords):
                    continue
            elif not re.search(r"\s(ERROR|CRITICAL|WARNING)\s", block["lines"][0]):
                continue
            blocks.append(block)
    blocks.sort(key=lambda b: b["when"], reverse=True)
    return blocks[:limit]


def collect_notifications(
    api: Api,
    since: dt.datetime,
    until: dt.datetime,
    keywords: list[str],
) -> list[dict]:
    out = []
    for n in api.ws_call("persistent_notification/get") or []:
        created = None
        if n.get("created_at"):
            try:
                created = dt.datetime.fromisoformat(
                    str(n["created_at"]).replace("Z", "+00:00")
                )
            except ValueError:
                created = None
        if created and not (since <= created <= until):
            continue
        blob = f"{n.get('title') or ''}\n{n.get('message') or ''}".lower()
        if keywords and not any(k in blob for k in keywords):
            continue
        out.append(
            {
                "created_at": created,
                "title": n.get("title"),
                "message": n.get("message"),
                "notification_id": n.get("notification_id"),
            }
        )
    out.sort(key=lambda n: n["created_at"] or dt.datetime.min.replace(tzinfo=UTC), reverse=True)
    return out


def fetch_logbook(api: Api, start: dt.datetime, end: dt.datetime) -> list[dict]:
    q = urllib.parse.urlencode({"end_time": iso(end)})
    try:
        return api.get(f"/api/logbook/{urllib.parse.quote(iso(start))}?{q}") or []
    except urllib.error.HTTPError as err:
        if err.code == 404:
            return []
        raise


def collect_captures(
    api: Api,
    since: dt.datetime,
    until: dt.datetime,
    item: str | None,
    keywords: list[str],
    item_strict: bool,
    limit: int,
) -> list[dict]:
    """Durable watchdog captures: logbook.log entries written when an alert fires.

    Scanned in <=24h slices so a wide --since never pulls the whole window in one
    response. Recorder keeps them for purge_keep_days (10 by default).
    """
    out: list[dict] = []
    cursor = max(since, until - CAPTURE_MAX_AGE)
    while cursor < until:
        chunk_end = min(cursor + dt.timedelta(hours=24), until)
        for e in fetch_logbook(api, cursor, chunk_end):
            if e.get("name") != CAPTURE_NAME:
                continue
            entity = str(e.get("entity_id") or "")
            if item and entity.split(".")[-1] != item:
                continue
            message = str(e.get("message") or "")
            # A push body is often truncated, so an item derived from the push is
            # enough on its own; an explicit --item still honours --grep.
            if keywords and (item_strict or not item) and not any(
                k in message.lower() for k in keywords
            ):
                continue
            out.append(e)
        cursor = chunk_end
    out.sort(key=lambda e: str(e.get("when") or ""), reverse=True)
    return out[:limit]


def collect_logbook(
    api: Api,
    since: dt.datetime,
    until: dt.datetime,
    keywords: list[str],
    limit: int,
) -> list[dict]:
    out = []
    for e in fetch_logbook(api, since, until):
        entity = e.get("entity_id") or ""
        if entity.startswith(("automation.", "script.", "input_text.")):
            out.append(e)
        elif keywords:
            blob = f"{e.get('name') or ''}\n{e.get('message') or ''}".lower()
            if any(k in blob for k in keywords):
                out.append(e)
    out.sort(key=lambda e: str(e.get("when") or ""), reverse=True)
    return out[:limit]


# --------------------------------------------------------------------------- #
# Rendering
# --------------------------------------------------------------------------- #
def stamp(value: dt.datetime | None, tz: ZoneInfo) -> str:
    if value is None:
        return "—"
    return value.astimezone(tz).strftime("%Y-%m-%d %H:%M:%S %Z")


def section(title: str) -> None:
    print()
    print(f"=== {title} ===")


def render(meta: dict, data: dict, tz: ZoneInfo, verbose: bool) -> None:
    print("HA ERROR CONTEXT")
    print(
        f"instance   : {meta['ha_url']}  (HA {meta.get('version')}, {meta.get('state')})"
    )
    print(f"window     : {stamp(meta['since'], tz)} → {stamp(meta['until'], tz)}")
    if meta.get("notification"):
        print(f"notification: {meta['notification']}")
    print(
        f"matched    : captures={len(data['captures'])}, "
        f"system_log={len(data['system_log'])}, "
        f"traces={len(data['traces'])}, logblocks={len(data['log_blocks'])}, "
        f"notifications={len(data['notifications'])}, logbook={len(data['logbook'])}"
    )
    print(
        "note       : captures are written by the watchdog and kept ~10 days (recorder); "
        "system_log keeps ~50 entries in memory; traces keep stored_traces runs each; "
        "the log file rotates ~daily."
    )

    section("CAPTURED FAILURES (durable; written by the watchdog on each alert)")
    if not data["captures"]:
        print("(no captures in window; nothing alerted, or the entries aged past recorder purge)")
    for e in data["captures"]:
        label = e.get("entity_id") or e.get("domain") or "?"
        print(f"\n[{stamp(to_dt(e.get('when')), tz)}] {label}")
        for line in str(e.get("message") or "").splitlines():
            print(f"  {line}")

    section("SYSTEM LOG (structured; full exception text)")
    if not data["system_log"]:
        print("(no matching entries)")
    for e in data["system_log"]:
        print(
            f"\n[{stamp(e['timestamp'], tz)}] {e['level']} x{e['count']}  {e['name']}"
        )
        if e["first_occurred"] and e["first_occurred"] != e["timestamp"]:
            print(f"  first seen : {stamp(e['first_occurred'], tz)}")
        if e["source"]:
            src = e["source"]
            if isinstance(src, (list, tuple)) and src:
                src = f"{src[0]}:{src[1]}" if len(src) > 1 else src[0]
            print(f"  source     : {src}")
        for i, msg in enumerate(e["messages"]):
            label = "message" if i == 0 else f"variant {i}"
            print(f"  {label:<10} : {msg}")
        if e["exception"]:
            print("  traceback  :")
            for line in e["exception"].rstrip().splitlines():
                print(f"    {line}")

    section("AUTOMATION / SCRIPT TRACES")
    if not data["traces"]:
        print("(no traces in window)")
    for t in data["traces"]:
        if not t["failed"] and not verbose:
            print(
                f"[{stamp(t['start'], tz)}] ok  {t['domain']}.{t['item_id']}"
                f"  exec={t['script_execution']}  last_step={t['last_step']}"
            )
            continue
        flag = "FAILED" if t["failed"] else "ok"
        print(
            f"\n[{stamp(t['start'], tz)}] {flag}  {t['domain']}.{t['item_id']}"
            f"  run={t['run_id']}"
        )
        print(
            f"  state={t['state']}  script_execution={t['script_execution']}  "
            f"last_step={t['last_step']}"
        )
        print(f"  trigger    : {truncate(json.dumps(t['trigger'], default=str), 200)}")
        if t.get("error"):
            print(f"  error      : {t['error']}")
        if t.get("context"):
            print(
                f"  context    : id={t['context'].get('id')} "
                f"parent={t['context'].get('parent_id')}"
            )
        for item in t["errors"]:
            print(f"  failing step {item['path']}:")
            for line in item["error"].rstrip().splitlines():
                print(f"    {line}")
            cfg = item.get("step_config")
            if cfg is not None:
                print("    step config:")
                text = cfg if isinstance(cfg, str) else json.dumps(cfg, indent=2, default=str)
                for line in text.splitlines():
                    print(f"      {line}")
        if verbose and t.get("finish"):
            print(f"  finished   : {stamp(t['finish'], tz)}")

    section("LOG FILE (durable; includes traceback continuation lines)")
    if not data["log_blocks"]:
        print("(no matching log blocks; widen --since or check rotated logs)")
    for b in data["log_blocks"]:
        print(f"\n--- {b['file']} @ {stamp(b['when'], tz)} ---")
        for line in b["lines"]:
            print(f"  {line}")

    if data["logbook"]:
        section("LOGBOOK (automation/script + keyword matches)")
        for e in data["logbook"]:
            when = e.get("when")
            label = e.get("name") or e.get("entity_id") or e.get("domain")
            msg = truncate(str(e.get("message") or e.get("state") or ""), 160)
            ctx = (e.get("context_id") or "")[:8]
            print(f"  {when}  {label}  {msg}  ctx={ctx}")

    if data["notifications"]:
        section("PERSISTENT NOTIFICATIONS")
        for n in data["notifications"]:
            print(f"\n  [{stamp(n['created_at'], tz)}] {n['title']}")
            for line in str(n["message"]).splitlines():
                print(f"    {line}")

    if not any(
        data[k]
        for k in (
            "captures",
            "system_log",
            "traces",
            "log_blocks",
            "notifications",
            "logbook",
        )
    ):
        print()
        print("No evidence found for this window/keyword. Try: --since 48h, drop --item,")
        print("or grep the rotated logs directly:")
        print(f"  grep -nE 'pos 2|Error executing script' {meta['log_file']}*")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Read-only evidence dump for a Home Assistant error notification.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument("--ha-url", default=os.environ.get("HA_URL", "http://127.0.0.1:8123"))
    parser.add_argument(
        "--token-file",
        default=os.environ.get("HA_TOKEN_FILE"),
        help="default: ~/.config/opencode/secrets/ha-<hostname>-token",
    )
    parser.add_argument("--since", default="6h", help="e.g. 90m, 6h, 2d, today, ISO timestamp")
    parser.add_argument("--until", default="now", help="default now")
    parser.add_argument(
        "--notification",
        help='phone text, e.g. "fireplace_on: Error executing script. ..." (sets item + keyword)',
    )
    parser.add_argument("--item", help="automation/script item_id, e.g. fireplace_on")
    parser.add_argument("--grep", action="append", default=[], help="keyword (repeatable, any match)")
    parser.add_argument("--domain", action="append", choices=["automation", "script"])
    parser.add_argument("--limit", type=int, default=8, help="max entries per section")
    parser.add_argument("--log-file", default=DEFAULT_LOG)
    parser.add_argument("--logbook", action="store_true", help="also query /api/logbook (noisy)")
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    parser.add_argument("--out", help="also write the report to this file")
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args(argv)

    token_file = args.token_file
    if not token_file:
        token_file = os.path.join(DEFAULT_TOKEN_DIR, f"ha-{socket.gethostname().split('.')[0]}-token")
    token_path = Path(token_file).expanduser()
    if not token_path.is_file():
        raise SystemExit(f"error: token file not found: {token_path} (use --token-file)")
    token = token_path.read_text().strip()
    if not token:
        raise SystemExit(f"error: token file is empty: {token_path}")

    api = Api(args.ha_url, token)
    cfg = collect_config(api)
    tz = ZoneInfo(cfg["time_zone"] or "UTC")
    now = dt.datetime.now(UTC)
    since = parse_time(args.since, now, tz)
    until = parse_time(args.until, now, tz)
    if since > until:
        since, until = until, since

    keywords = [k.lower() for k in args.grep if k.strip()]
    item = args.item
    item_strict = bool(args.item)
    if args.notification:
        m = re.match(r"^\s*([A-Za-z0-9_]+)\s*[:：]\s*(.+)$", args.notification, re.S)
        if m:
            item = item or m.group(1)
            body = m.group(2).strip()
        else:
            body = args.notification.strip()
        # both the whole body and its head, since the push may be truncated
        keywords.append(body.lower())
        if len(body) > 60:
            keywords.append(body[:60].lower())
    if item:
        item = re.sub(r"^(?:automation|script)\.", "", item)

    domains = args.domain or ["automation", "script"]
    log_item = item if item_strict else None

    data = {
        "captures": collect_captures(
            api, since, until, item, keywords, item_strict, args.limit
        ),
        "system_log": system_log_matches(
            collect_system_log(api), since, until, keywords, log_item
        )[: args.limit],
        "traces": collect_traces(api, domains, item, since, until, keywords, args.limit),
        "log_blocks": collect_log_blocks(
            args.log_file, tz, since, until, keywords, log_item, args.limit
        ),
        "notifications": collect_notifications(api, since, until, keywords)[: args.limit],
        "logbook": collect_logbook(api, since, until, keywords, args.limit) if args.logbook else [],
    }
    api.close()

    meta = {
        "ha_url": args.ha_url,
        "version": cfg.get("version"),
        "state": cfg.get("state"),
        "time_zone": cfg.get("time_zone"),
        "since": since,
        "until": until,
        "notification": args.notification,
        "item": item,
        "keywords": keywords,
        "log_file": os.path.expanduser(args.log_file),
    }

    if args.json:
        payload = json.loads(json.dumps({"meta": meta, "data": data}, default=str))
        text = json.dumps(payload, indent=2, sort_keys=False)
    else:
        import io

        buf = io.StringIO()
        stdout, sys.stdout = sys.stdout, buf
        try:
            render(meta, data, tz, args.verbose)
        finally:
            sys.stdout = stdout
        text = buf.getvalue()

    print(text)
    if args.out:
        Path(args.out).expanduser().write_text(text)
        print(f"\n[wrote {args.out}]", file=sys.stderr)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (RuntimeError, ConnectionError, urllib.error.URLError) as err:
        print(f"error: {err}", file=sys.stderr)
        sys.exit(1)
