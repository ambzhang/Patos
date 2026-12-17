import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from desktop_setup import configure_codex, enable_harness, packaged_binary


RELAY = Path(__file__).resolve().parent


class StandaloneTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()

    def test_managed_connector_migration(self):
        self.assertTrue(packaged_binary("/Downloads/Patos-Relay-CLI-0.8.16-macOS-universal2/patos"))
        self.assertFalse(packaged_binary("/other/patos"))
        old = Path("/Apps/Patos.app/Contents/Resources/Relay")
        new = self.root / "patos-relay" / "current"
        profile = self.root / "cordis.patch.yml"
        profile.write_text("# Existing settings\n- id: other\n  disabled: true\n", encoding="utf-8")
        enable_harness(self.root, old/"deepseek_host.mjs")
        disabled = "- id: patos-chat-relay\n  disabled: true\n"
        profile.write_text(profile.read_text() + disabled)
        enable_harness(self.root, new/"deepseek_host.mjs", standalone=True)
        self.assertIn(str(new/"deepseek_host.mjs"), profile.read_text())
        self.assertNotIn(str(old), profile.read_text())
        self.assertTrue(profile.read_text().endswith(disabled))
        self.assertIn("disabled: true", (self.root/"cordis.patch.before-patos.yml").read_text())

        entry = {"enabled": True, "transport": {
            "command": "/usr/bin/python3",
            "args": ["-B", str(old/"desktop_bridge.py"), "codex"],
        }}
        get_config = SimpleNamespace(returncode=0, stdout=json.dumps(entry))
        python = "/usr/local/bin/python3"
        with patch("desktop_setup.subprocess.run", side_effect=[get_config, None]) as commands:
            configure_codex("/Apps/codex", new/"desktop_bridge.py", python, standalone=True)
            self.assertEqual(commands.call_args.args[0][-4:], [python, "-B", str(new/"desktop_bridge.py"), "codex"])
        with patch("desktop_setup.subprocess.run", side_effect=[get_config, None]) as commands:
            executable = self.root/"patos-relay/binary/patos"
            configure_codex("/Apps/codex", executable, str(executable), standalone=True, frozen=True)
            self.assertEqual(commands.call_args.args[0][-3:], [str(executable), "desktop", "codex"])
        entry["transport"]["args"][1] = "/Other/desktop_bridge.py"
        with patch("desktop_setup.subprocess.run",
                   return_value=SimpleNamespace(returncode=0, stdout=json.dumps(entry))) as commands:
            with self.assertRaises(ValueError):
                configure_codex("/Apps/codex", new/"desktop_bridge.py", python, standalone=True)
            self.assertEqual(commands.call_count, 1)
        entry["transport"].update(args=["-B", str(old/"desktop_bridge.py"), "codex"], cwd="/custom")
        with patch("desktop_setup.subprocess.run",
                   return_value=SimpleNamespace(returncode=0, stdout=json.dumps(entry))) as commands:
            with self.assertRaises(ValueError):
                configure_codex("/Apps/codex", new/"desktop_bridge.py", python, standalone=True)
            self.assertEqual(commands.call_count, 1)

    def test_extracted_cli_installs_and_relays_without_app(self):
        archives = self.root/"archives"
        subprocess.run([sys.executable, "-B", RELAY/"package_cli.py", archives],
                       check=True, stdout=subprocess.DEVNULL, timeout=15)
        archive, = archives.glob("*.tar.gz")
        with tarfile.open(archive) as bundle:
            self.assertTrue(all(not member.issym() and ".app/" not in member.name for member in bundle))
            bundle.extractall(self.root)
        package, = (path for path in self.root.glob("Patos-Relay-CLI-*") if path.is_dir())
        self.assertEqual((package/"LICENSE").read_bytes(), (RELAY.parent/"LICENSE").read_bytes())
        for name in ("README.md", "README.en.md"):
            self.assertEqual((package/name).read_bytes(), (RELAY/"standalone"/name).read_bytes())
        prefix = self.root/"User's CLI"
        (prefix/"bin").mkdir(parents=True)
        existing = prefix/"bin/patos"
        existing.write_text("existing command")
        isolated = patch.dict(os.environ, {"PATOS_DISABLE_DESKTOP": "1", "PATOS_RELAY_STATE_DIR": str(self.root/"runtime-state")})
        isolated.start()
        self.addCleanup(isolated.stop)
        installer = [str(package/"install.sh"), "--prefix", str(prefix)]
        failed = subprocess.run(installer, capture_output=True, text=True, timeout=15)
        self.assertNotEqual(failed.returncode, 0)
        self.assertEqual(existing.read_text(), "existing command")
        for _ in range(2):
            subprocess.run([*installer, "--command", "patos-relay"], check=True,
                           capture_output=True, timeout=15)
        cli = prefix/"bin/patos-relay"
        self.assertTrue(cli.is_symlink() and cli.resolve().is_relative_to(prefix))
        package.rename(self.root/"archive-moved-after-install")
        with socket.socket() as listener:
            listener.bind(("127.0.0.1",0))
            port = listener.getsockname()[1]
        environment = dict(os.environ, HOME=str(self.root), PATOS_DISABLE_DESKTOP="1",
                           PATOS_RELAY_STATE_DIR=str(self.root/"runtime-state"), PATOS_RELAY_PORT=str(port))

        def command(*argv, input_text=None):
            result = subprocess.run([str(cli), *argv], env=environment, capture_output=True,
                                    text=True, timeout=15, input=input_text)
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout

        self.addCleanup(command, "relay", "stop")
        group = json.loads(command("start", "-n", "2", "--json"))
        self.assertIn("在线", command("relay", "status"))

        def host(client, op, **fields):
            response = json.loads(command("connector", "--client", client,
                                          input_text=json.dumps({"id": 1, "op": op, **fields})+"\n"))
            self.assertEqual(response["id"], 1)
            self.assertNotIn("error", response)
            return response["result"]

        clients = ("terminal-a", "terminal-b")
        bindings = []
        for i, client in enumerate(clients):
            invite = group["members"][i]["instructions"].splitlines()[0]
            row = host(client, "bind", chat=client, invite=invite)
            bindings.append({"chat":row["chat"], "group":row["group"]})
        for sender in range(2):
            receiver = 1-sender
            host(clients[sender], "send", event="smoke-1", to=f"agent-{receiver+1}", text="cli message",
                 **bindings[sender])
            message, = host(clients[receiver], "pending", **bindings[receiver])
            self.assertTrue(message["text"].endswith("\ncli message"))
            host(clients[receiver], "ack", requestId=message["requestId"], text=message["text"],
                 **bindings[receiver])
            self.assertEqual(host(clients[receiver], "pending", **bindings[receiver]), [])
        command("start", "-n", "3")
        self.assertEqual(host(clients[0], "bindings"), [])


if __name__ == "__main__":
    unittest.main()
