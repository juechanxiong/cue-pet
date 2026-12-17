#!/usr/bin/env python3
"""
Antigravity Lifecycle Hook -> HarnessPet local event bridge.
Appends lightweight JSON lines into ~/.harness-pet/events.jsonl.
Never blocks or disrupts the agent loop.
"""

import json
import os
import sqlite3
import sys
import time

EVENTS_FILE = os.path.expanduser("~/.harness-pet/events.jsonl")
SUMMARIES_DB = os.path.expanduser("~/.gemini/antigravity/conversation_summaries.db")
MAX_EVENTS_BYTES = 2 * 1024 * 1024
KEEP_TAIL_BYTES = 64 * 1024

FRIENDLY_TOOLS = {
    "run_command": "终端命令",
    "read_file": "读取文件",
    "write_file": "写入文件",
    "edit_file": "编辑代码",
    "search_web": "网页搜索",
    "invoke_subagent": "子代理任务",
    "ask_question": "等待提问回复",
    "update_steps": "更新步骤",
    "update_focus": "更新进度",
}


def _query_conv_summary(uri: str, conv_id: str):
    con = sqlite3.connect(uri, uri=True, timeout=0.25)
    try:
        try:
            cur = con.execute(
                "SELECT title, parent_conversation_id, step_count, project_id FROM conversation_summaries WHERE conversation_id = ?",
                (conv_id,),
            )
        except sqlite3.OperationalError as exc:
            if "no such column" in str(exc).lower():
                cur = con.execute(
                    "SELECT title, parent_conversation_id, step_count FROM conversation_summaries WHERE conversation_id = ?",
                    (conv_id,),
                )
            else:
                raise
        return cur.fetchone()
    finally:
        con.close()


def lookup_conv_meta(conv_id: str):
    title = ""
    is_subagent = False
    step_count = 0
    project_id = ""
    if not conv_id or not os.path.exists(SUMMARIES_DB):
        return title, is_subagent, step_count, project_id
    row = None
    try:
        try:
            row = _query_conv_summary(f"file:{SUMMARIES_DB}?mode=ro", conv_id)
        except sqlite3.OperationalError:
            if not os.path.exists(SUMMARIES_DB + "-wal"):
                row = _query_conv_summary(f"file:{SUMMARIES_DB}?mode=ro&immutable=1", conv_id)
    except Exception:
        row = None
    if row:
        title = (row[0] or "").strip()
        is_subagent = bool((row[1] or "").strip())
        step_count = int(row[2] or 0)
        if len(row) > 3:
            project_id = (row[3] or "").strip()
    return title, is_subagent, step_count, project_id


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


def extract_question(args: dict) -> str:
    try:
        qs = args.get("questions")
        if isinstance(qs, str):
            qs = json.loads(qs)
        if isinstance(qs, list) and qs and isinstance(qs[0], dict):
            q = (qs[0].get("question") or "").strip()
            if q:
                return f"提问：{q[:66]}"
    except Exception:
        pass
    return "Antigravity 向你发起了提问，等你选择"


def main():
    raw = sys.stdin.read()
    if not raw.strip():
        sys.stdout.write("{}\n")
        return

    try:
        payload = json.loads(raw)
    except Exception:
        sys.stdout.write("{}\n")
        return

    event = payload.get("hookEventName") or ""
    conv_id = payload.get("conversationId") or ""
    last_input = (payload.get("lastUserInput") or "").strip()
    now = time.time()

    title, is_subagent, step_count, project_id = lookup_conv_meta(conv_id)
    if not title:
        title = last_input[:36] if last_input else "Antigravity 会话"

    if event == "PreToolUse":
        tc = payload.get("toolCall") or {}
        name = tc.get("name") or ""
        if name == "ask_question":
            args = tc.get("args") or {}
            step_idx = payload.get("stepIdx") or step_count
            append_event({
                "harness": "antigravity",
                "hostHarness": "antigravity",
                "phase": "needs_input",
                "sessionId": conv_id,
                "title": title,
                "detail": extract_question(args),
                "eventId": f"agy-q-{conv_id}-{step_idx}",
                "projectId": project_id,
                "timestamp": now,
                "isSubagent": is_subagent,
            })
        # Always allow matched ask_question (and any fallback PreToolUse)
        sys.stdout.write(json.dumps({"decision": "allow"}) + "\n")
        return

    if event == "SessionStart":
        if not is_subagent:
            append_event({
                "harness": "antigravity",
                "hostHarness": "antigravity",
                "phase": "working",
                "sessionId": conv_id,
                "title": title,
                "detail": "新会话已开始",
                "projectId": project_id,
                "timestamp": now,
                "isSubagent": is_subagent,
            })
        sys.stdout.write("{}\n")
        return

    if event == "PreInvocation":
        if not is_subagent:
            inv = payload.get("invocationNum") or 1
            append_event({
                "harness": "antigravity",
                "hostHarness": "antigravity",
                "phase": "working",
                "sessionId": conv_id,
                "title": title,
                "detail": f"正在思考与规划（第 {inv} 轮）",
                "projectId": project_id,
                "timestamp": now,
                "isSubagent": is_subagent,
            })
        sys.stdout.write("{}\n")
        return

    if event == "PostToolUse":
        if is_subagent:
            sys.stdout.write("{}\n")
            return
        tc = payload.get("toolCall") or {}
        name = tc.get("name") or ""
        err = payload.get("error") or ""
        friendly = FRIENDLY_TOOLS.get(name, name)
        detail = f"工具出错: {friendly}" if err else f"已完成: {friendly}"
        append_event({
            "harness": "antigravity",
            "hostHarness": "antigravity",
            "phase": "working",
            "sessionId": conv_id,
            "title": title,
            "detail": detail,
            "projectId": project_id,
            "timestamp": now,
            "isSubagent": is_subagent,
            "isProgressUpdate": True,
        })
        sys.stdout.write("{}\n")
        return

    if event == "Stop":
        reason = (payload.get("terminationReason") or "").upper()
        err = (payload.get("error") or "").strip()
        if reason == "ERROR":
            append_event({
                "harness": "antigravity",
                "hostHarness": "antigravity",
                "phase": "error",
                "sessionId": conv_id,
                "title": title,
                "detail": err[:75] if err else "执行发生错误，请切回 Antigravity 查看",
                "eventId": f"agy-err-{conv_id}-{step_count}",
                "projectId": project_id,
                "timestamp": now,
                "isSubagent": is_subagent,
            })
        elif reason in ("MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED"):
            append_event({
                "harness": "antigravity",
                "hostHarness": "antigravity",
                "phase": "needs_input",
                "sessionId": conv_id,
                "title": title,
                "detail": "已达到单轮步数或预算上限，需要你确认是否继续",
                "eventId": f"agy-limit-{conv_id}-{step_count}",
                "projectId": project_id,
                "timestamp": now,
                "isSubagent": is_subagent,
            })
        elif reason == "USER_CANCELED":
            append_event({
                "harness": "antigravity",
                "hostHarness": "antigravity",
                "phase": "idle",
                "sessionId": conv_id,
                "title": title,
                "detail": "",
                "projectId": project_id,
                "timestamp": now,
                "isSubagent": is_subagent,
            })
        else:
            append_event({
                "harness": "antigravity",
                "hostHarness": "antigravity",
                "phase": "completed",
                "sessionId": conv_id,
                "title": title,
                "detail": "本轮任务已完成，点击切回 Antigravity 查看",
                "eventId": f"agy-done-{conv_id}-{step_count}",
                "projectId": project_id,
                "timestamp": now,
                "isSubagent": is_subagent,
            })
        sys.stdout.write("{}\n")
        return

    sys.stdout.write("{}\n")


if __name__ == "__main__":
    main()
