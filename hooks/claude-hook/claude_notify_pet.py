#!/usr/bin/env python3
"""
Optional Claude Code Hook -> HarnessPet bridge.
Supports Stop, Notification, PermissionRequest, PreToolUse, PostToolUse, UserPromptSubmit events in ~/.claude/settings.json.
"""

import json
import os
import sys
import time
import uuid

EVENTS_FILE = os.path.expanduser("~/.harness-pet/events.jsonl")
MAX_EVENTS_BYTES = 2 * 1024 * 1024
KEEP_TAIL_BYTES = 64 * 1024


def append_event(obj: dict):
    try:
        os.makedirs(os.path.dirname(EVENTS_FILE), exist_ok=True)
        line_bytes = (json.dumps(obj, ensure_ascii=False) + "\n").encode("utf-8")
        # Safe tail-preserving 2MB compaction via atomic rename (keeps last 64KB aligned to '\n')
        if os.path.exists(EVENTS_FILE) and os.path.getsize(EVENTS_FILE) > MAX_EVENTS_BYTES:
            tmp_path = f"{EVENTS_FILE}.tmp.{os.getpid()}"
            try:
                size = os.path.getsize(EVENTS_FILE)
                with open(EVENTS_FILE, "rb") as rf:
                    rf.seek(max(0, size - KEEP_TAIL_BYTES))
                    tail = rf.read()
                first_nl = tail.find(b"\n")
                tail = tail[first_nl + 1 :] if first_nl != -1 else b""
                if tail and not tail.endswith(b"\n"):
                    last_nl = tail.rfind(b"\n")
                    tail = tail[: last_nl + 1] if last_nl != -1 else b""
                with open(tmp_path, "wb") as wf:
                    wf.write(tail)
                    wf.write(line_bytes)
                os.replace(tmp_path, EVENTS_FILE)
                return
            except Exception:
                try:
                    if os.path.exists(tmp_path):
                        os.unlink(tmp_path)
                except Exception:
                    pass
        fd = os.open(EVENTS_FILE, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
        try:
            os.write(fd, line_bytes)
        finally:
            os.close(fd)
    except Exception:
        pass


def _extract_ask_question(tool_input) -> str:
    if not isinstance(tool_input, dict):
        return ""
    qs = tool_input.get("questions")
    if isinstance(qs, list) and qs and isinstance(qs[0], dict):
        q = (qs[0].get("question") or "").strip()
        if q:
            return q[:64]
    q = (tool_input.get("question") or "").strip()
    return q[:64] if q else ""


def main():
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except Exception:
        payload = {}

    ev_name = payload.get("hook_event_name") or payload.get("hookEventName") or ""
    sid = payload.get("session_id") or "claude-hook"
    cwd = payload.get("cwd") or ""
    env_hint = " ".join([
        os.environ.get("ANTHROPIC_BASE_URL", ""),
        os.environ.get("ANTHROPIC_MODEL", ""),
        os.environ.get("ANTHROPIC_DEFAULT_SONNET_MODEL", ""),
        str(payload.get("model") or ""),
    ]).lower()
    is_glm = any(k in env_hint for k in ("glm", "bigmodel.cn", "zhipu", "z.ai"))
    harness_key = "glm" if is_glm else "claude"
    actor = "GLM" if is_glm else "Claude"
    title = os.path.basename(cwd) if cwd else f"{actor} Code"
    now = time.time()

    if ev_name == "PermissionRequest":
        tool = payload.get("tool_name") or ""
        append_event({
            "harness": harness_key,
            "hostHarness": "claude",
            "phase": "needs_approval",
            "sessionId": sid,
            "title": f"{actor} · {title}",
            "detail": f"请求批准执行工具：{tool}" if tool else f"{actor} 正在等待你批准权限",
            "eventId": f"{harness_key}-perm-{sid}-{int(now * 10)}",
            "timestamp": now,
        })
    elif ev_name == "Notification":
        msg = (payload.get("message") or payload.get("title") or "").strip()
        ntype = (payload.get("notification_type") or "").lower()
        phase = "needs_approval" if "permission" in ntype else "needs_input"
        append_event({
            "harness": harness_key,
            "hostHarness": "claude",
            "phase": phase,
            "sessionId": sid,
            "title": f"{actor} · {title}",
            "detail": msg[:75] if msg else f"{actor} 正在等待你的输入",
            "eventId": f"{harness_key}-notif-{uuid.uuid4().hex[:8]}",
            "timestamp": now,
        })
    elif ev_name == "PreToolUse":
        tool = (payload.get("tool_name") or "").strip()
        if tool in ("AskUserQuestion", "ask_user_question"):
            q = _extract_ask_question(payload.get("tool_input"))
            append_event({
                "harness": harness_key,
                "hostHarness": "claude",
                "phase": "needs_input",
                "sessionId": sid,
                "title": f"{actor} · {title}",
                "detail": f"提问：{q}" if q else f"{actor} 正在向你提问，等你回复",
                "eventId": f"{harness_key}-ask-{sid}-{int(now * 10)}",
                "timestamp": now,
            })
        else:
            append_event({
                "harness": harness_key,
                "hostHarness": "claude",
                "phase": "working",
                "sessionId": sid,
                "title": f"{actor} · {title}",
                "detail": f"正在执行工具：{tool}" if tool else f"{actor} 正在执行工具…",
                "timestamp": now,
                "isProgressUpdate": True,
            })
    elif ev_name == "PostToolUse":
        tool = (payload.get("tool_name") or "").strip()
        append_event({
            "harness": harness_key,
            "hostHarness": "claude",
            "phase": "working",
            "sessionId": sid,
            "title": f"{actor} · {title}",
            "detail": f"已完成工具：{tool}，继续执行中…" if tool else f"{actor} 继续思考与执行…",
            "timestamp": now,
            "isProgressUpdate": True,
        })
    elif ev_name == "Stop":
        append_event({
            "harness": harness_key,
            "hostHarness": "claude",
            "phase": "completed",
            "sessionId": sid,
            "title": f"{actor} · {title}",
            "detail": f"本轮任务已完成，点击切回 {actor}",
            "eventId": f"{harness_key}-stop-{sid}-{int(now)}",
            "timestamp": now,
        })
    elif ev_name == "UserPromptSubmit":
        append_event({
            "harness": harness_key,
            "hostHarness": "claude",
            "phase": "working",
            "sessionId": sid,
            "title": f"{actor} · {title}",
            "detail": f"{actor} 正在思考与执行…",
            "timestamp": now,
        })


if __name__ == "__main__":
    main()
