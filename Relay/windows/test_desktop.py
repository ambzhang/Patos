"""Windows-only smoke test. Use disposable profiles and synthetic desktop transcripts."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4


def verify(exe):
    with TemporaryDirectory(prefix="patos fixture ") as d:
        home = Path(d)
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        env = dict(os.environ, PATOS_DISABLE_DESKTOP="1", PATOS_RELAY_PORT=str(port),
                   PATOS_RELAY_STATE_DIR=str(home/"relay"), USERPROFILE=d,
                   CODEX_HOME=str(home/"codex"), DSH_HOME=str(home/"dsh"),
                   LOCALAPPDATA=str(home/"local"))
        def cli(*args,payload=None):
            result = subprocess.run([exe,*args],stdin=subprocess.DEVNULL if payload is None else None,
                                    input=json.dumps(payload)+"\n" if payload else None,
                                    env=env,encoding='utf-8',capture_output=True,timeout=60)
            assert not result.returncode, (args,result.stderr[-1000:])
            return result.stdout.strip()
        try:
            group = json.loads(cli("start","-n","3","--json"))
            assert group==json.loads(cli("relay","current"))
            assert group["members"][0]["instructions"].startswith("PATOS-INVITE L1-")
            print("3-member LAN group OK",flush=True)
            cid, aid = str(uuid4()), str(uuid4())
            transcript = home/"codex/sessions/2026/12/14"/("rollout-test-"+cid+".jsonl")
            transcript.parent.mkdir(parents=True)
            transcript.write_text("",encoding="utf-8")
            hookfile=home/".gemini/antigravity/brain"/aid/".system_generated/logs/transcript.jsonl"
            hookfile.parent.mkdir(parents=True)
            hookfile.touch()
            response=json.loads(cli("desktop","codex",payload={
                "method":"tools/call","id":1,"params":{"name":"bind_chat","_meta":{"threadId":cid},
                 "arguments":{"invite":group["members"][0]["instructions"].splitlines()[0]}}}))
            assert "agent-1" in response["result"]["content"][0]["text"], response.get("result",{}).get("isError")
            response=json.loads(cli("desktop","hook",payload={
              "conversationId":aid,"lastUserInput":group["members"][1]["instructions"]}))
            assert "agent-2" in response["injectSteps"][0]["systemMessage"]["systemMessage"]
            third=json.loads(cli("connector","--client","deepseek-harness",payload={
              "op":"bind","chat":"opaque-room-id","id":1,"invite":group["members"][2]["instructions"].splitlines()[0]}))
            assert third["result"]["member"]=="agent-3"
            print("Codex MCP, Antigravity hook and stdio host fixture bindings OK",flush=True)
            assert len(cli("relay","bindings").splitlines())==3
            cli("relay","restart")
            assert len(cli("relay","bindings").splitlines())==3
            print("restart retained all three bindings",flush=True)
        finally:
            cli("relay","stop")


if __name__ == "__main__":
    assert sys.platform=="win32"
    verify(Path(sys.argv[1]).absolute())
