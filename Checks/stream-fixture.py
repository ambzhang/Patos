#!/usr/bin/python3
"""Deterministic offline app-server fixture used only by --check-performance."""
from pathlib import Path
import time
import json
import re
import sys
import uuid


def send(obj):
    print(json.dumps(obj), flush=True)


def notice(method, params):
    send({"method": method, "params": params})


for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    if "id" not in msg:
        continue
    params = msg.get("params", {})
    reply = {}
    if method in ("thread/start", "thread/resume"):
        reply = {"thread": {"id": params.get("threadId") or str(uuid.uuid4())}}
    send({"id": msg["id"], "result": reply})
    if method != "turn/start":
        continue
    prompt = params["input"][0]["text"]
    if "outputSchema" in params:
        roster = re.findall(r"\[([A-Fa-f0-9-]{36})\] W([012])", prompt)
        assert len(roster) == 3
        if "子 Agent 回传（" in prompt:
            assert all("RESULT-" + n in prompt for _, n in roster)
            final = json.dumps({"action": "answer", "answer": "ALL-THREE-RETURNED", "jobs": []})
        else:
            final = json.dumps({"action": "delegate", "answer": "", "jobs": [
                {"agent_id": uid, "task": "worker-" + n, "context_ids": []} for uid, n in roster]})
    else:
        n = re.search(r"worker-([012])", prompt).group(1)
        # All three real child processes must enter the worker phase together.
        gate = Path.cwd().parents[2] / "fixture-gate"
        assert gate.is_dir()
        (gate / n).touch()
        deadline = time.monotonic() + 12
        while not all((gate / str(i)).exists() for i in range(3)):
            if time.monotonic() > deadline:
                raise RuntimeError("workers did not start concurrently")
            time.sleep(0.01)
        prefix = "RESULT-" + n + " "
        notice("item/agentMessage/delta", {"delta": prefix})
        for i in range(2400):
            notice("item/agentMessage/delta", {"delta": "鸭"})
            if i % 15 == 0:
                notice("item/completed", {"item": {"type": "commandExecution", "command": "fixture-" + str(i), "exitCode": 0}})
        final = prefix + "鸭" * 2400
    notice("item/completed", {"item": {"type": "agentMessage", "text": final}})
    notice("turn/completed", {"turn": {"status": "completed"}})
