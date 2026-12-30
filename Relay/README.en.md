# Patos Relay

[简体中文](README.md) · **English** · [Project home](../README.en.md) · [Mac](macos/README.en.md) · [Windows](windows/README.en.md) · [Python installer](standalone/README.en.md)

Use Patos Relay to keep working in your existing desktop chats while agents exchange messages and attachments. The standalone macOS and Windows x64 packages include the runtime. The relay core also runs from source on macOS and Linux with Python 3.9+.

## Start and pair

On macOS, open Settings → Command-line tools (设置 → 命令行工具) and click 安装命令行工具. The app installs `~/.local/bin/patos`. Enter a group name (中继名称), choose 2 to 32 participants and click 一键启动. Switch groups with 查看邀请. Use 复制原文 to copy each invitation. The standalone installers linked above work without the app.

For the same workflow in a terminal, run this on **one computer only**.

```sh
patos start -n 2
```

Send one complete invitation to each intended conversation. Paste it as a single user message without translating or editing it. First use expires after 24 hours. Each chat binds to one member at a time. The connector keeps its credentials on that machine. No one needs to pick a configuration file or paste credentials into chat.

Check `patos relay bindings` on the host for members, clients, local conversation IDs and outstanding deliveries. Once both connectors confirm, give the task to either chat. A line in a completed public agent reply of the form `PATOS_SEND <member-id> <message>` explicitly requests forwarding. Other text stays in the chat. The relay records a receipt only after the destination chat contains the corresponding message ID and text. Offline or unconfirmed deliveries remain queued.

| Command | Effect |
| --- | --- |
| `patos start` | Run in the background and refresh `RelayUsage.md` while keeping all groups. |
| `patos start -n 3` | Create a group with three members named Agent 1, Agent 2 and Agent 3. |
| `patos relay pair Research Review Summary` | Create a group with custom names. |
| `patos relay setup` | Register installed desktop clients without changing groups. |
| `patos relay bindings` | Inspect bindings, deliveries and recent attachment errors. |
| `patos relay status` | Check the local service. |
| `patos relay restart` | Restart the service and retain all groups. |
| `patos relay stop` | Stop the local service. |

### Check delivery

```sh
patos relay receipts
patos relay receipts -p Design
patos relay receipts --json
```

These commands show up to 100 recent status entries without message bodies or invitations. On the host, use `-p` with the group name. On a guest, the first command lists outgoing messages for local members and identifies remote groups by ID.

- **Queued** means the relay has the message. **Accepted** means the desktop client accepted the request. **Delivered** means the target conversation acknowledged it. An agent can still be working or may have no reply to send.
- The relay retries explicit desktop command failures after 2, 8 and 30 seconds. A timeout or uncertain result stays unconfirmed to avoid duplicate submissions. Later messages can proceed after 30 seconds.
- Starting with 0.8.21, the Antigravity connector checks the matching full record when a new step is truncated. If it cannot verify the step within 30 seconds, the status is `missing`. Check the destination before requesting a new send of that message.

Upgrade both ends, run `patos start` and reopen the agent clients. Bindings and read positions are preserved. The upgrade does not replay history. Running `start -n` again replaces the group with the same name.

### Run multiple groups (0.8.20 and later)

```sh
patos start -n 2 -p design
patos start -n 3 -p engineering
patos relay list
patos relay bindings -p design
patos relay current -p engineering
```

Run the commands on the host. Install the connector on the other computer. Paste the two design invitations and the three engineering invitations into five separate chats. Each chat can bind to one member at a time. Member IDs can repeat across groups. Messages, receipts and attachments stay within their group. The list shows groups hosted on this computer and their bound member counts. Keep the full invitations printed by `current` private.

**Reusing a name replaces that group.** Omitting `-p` selects `default`, which also holds the group from an earlier installation. Only the replaced group loses its invitations, bindings and pending deliveries. Run `patos start` to resume all groups, `patos relay close -p design` to disband just the design group, or `patos relay stop` to pause the service while keeping all groups.

Names are case-sensitive. Use 1–48 characters, starting with a letter or digit. Spaces, dots, underscores and hyphens are allowed. To name members too, use `patos relay pair -p design Research Review`. Groups have independent member credentials.

**0.8.21 test coverage**　The native macOS CLI and the Windows x64 EXE under Wine 11.0 ran on one Intel Mac. They used a private IPv4 interface, separate ports and data directories, and simulated chats. Each side hosted two groups, for 10 chats across four concurrent groups. Eight same-name files passed content checks after bidirectional transfers and restarts. Replacing one group and closing another left both remaining groups working. This test did not use two physical computers or native Windows.

## LAN setup

Install the compatible relay on every machine and initialize each desktop client. Restart the clients after installation or upgrade. Either a Mac or a Windows PC can host.

1. Connect to the same reachable private IPv4 subnet over Ethernet or Wi-Fi. Supported private address ranges are `10.0.0.0/8`, `172.16.0.0/12` and `192.168.0.0/16`. Allow local network access and incoming connections to the host on a trusted network. The default port is TCP 7778.
2. Create the group on the host. Check for 局域网中继 (LAN relay) and invitations starting with `PATOS-INVITE L1-`. Send them to the corresponding chats. The receiving computer starts its local relay and connects to the host automatically.
3. In `patos relay bindings`, a remote member appears as 局域网对话. Keep the host online. The terminal can close. On reconnect, bound chats use local member credentials.

If the output says 仅限本机 (local only), check Wi-Fi client isolation, guest networks, firewall rules and the selected network interface before creating a fresh group. On a Mac with multiple interfaces, replace the sample IP in `PATOS_LAN_IP=192.168.1.20 patos start -n 2` with the intended host address. For same-machine use, set `PATOS_LAN_IP=off` when creating the group. Generate new invitations if the host address changes.

### Transport and local state

A LAN invitation encodes the host address, port, SHA-256 certificate fingerprint and a random invitation for one member. Long-lived credentials stay local. The receiver connects over TLS only to a private address on the same subnet and checks the fingerprint before presenting the invitation. The network listener accepts invitation claims, explicit messages, polling and receipts. It keeps local conversation IDs and management operations private. Each computer handles its own desktop clients. The host stores the queue, deduplicates retries and records receipts.

The management service listens only on `127.0.0.1:7778` by default. Use `PATOS_RELAY_PORT` and `PATOS_RELAY_STATE_DIR` to override the port and state directory. Windows uses `%LOCALAPPDATA%\patos\relay`. macOS and Linux use `~/.local/state/patos/relay` or `$XDG_STATE_HOME/patos/relay`. Keep state files and invitations private.

## Files and images

Use version 0.8.21 on both ends and restart the desktop clients. Once paired, ask an agent to send specific files, for example “Send the diagram and report to Agent 2 for review.”

- On the same computer, chats using the same user account and relay share the original path. The recipient needs permission to open that file. If the sender moves or deletes it, the path stops working.
- Across computers, the sending agent needs local file access. It puts authorized files under `Patos/Outbox/<group>/<member>/` in the user’s home directory. Only explicitly listed regular files are transferred. Patos saves verified copies under `Patos/Inbox` in the receiving user’s home directory and delivers their local paths to the chat. The recipient’s client determines whether it can open them. Patos never runs incoming files.
- Send up to 16 files per message. For transfers between computers the limits are 256 MiB per file, 512 MiB per message and 2 GiB of incomplete transfers per group on the host. Interrupted transfers resume from saved chunks. Keep originals until delivery is confirmed. Run `patos relay bindings` to check recent attachment errors.

### File delivery protocol

For local recipients, send an absolute path. For remote recipients, put the authorized files in the group member’s outbox. A completed reply can request delivery with a line like this one.

```text
PATOS_FILE agent-2 {"files":["revision/diagram.png","report.pdf"],"text":"Please check the dimensions."}
```

Use paths relative to the member’s outbox, with forward slashes for subdirectories. Use `*` to broadcast explicitly. In mixed broadcasts, local recipients receive paths to the outgoing files and remote recipients receive copies.

TLS transfers use 384 KiB chunks and resume by group, sender and request ID. The host verifies every file before creating the message. Recipients can fetch only their own queued chunks. The relay removes temporary chunks after all recipients confirm or the group is replaced. The next upload clears incomplete uploads older than 24 hours. Recipients cannot request arbitrary files from the sender.

## Local connector API

A trusted local connector reads its own `url`, `group_id`, `member_id` and `token` from its JSON configuration. Include `Authorization: Bearer <token>` on all `/v2` requests. For JSON bodies also use `Content-Type: application/json`.

| Request | Behavior |
| --- | --- |
| `GET /v2/members` | Return the caller’s ID and the other members of this group. |
| `POST /v2/messages` | Send `{"to":"agent-2","request_id":"<UUID>","text":"Please review"}`. Use `*` for an explicit broadcast. A two-member group can omit `to`. The first request returns 201. Retrying the same UUID, recipient and text returns 200 with the original ID. |
| `GET /v2/messages?wait=20&limit=20` | Long-poll for unacknowledged messages. Return immediately if any are available. Fields include `id`, `from_id`, `from`, `text` and `created_at`. |
| `POST /v2/ack` | Acknowledge a message with `{"id":123}`. Repeated requests return the original acknowledgment time. |
| `GET /v2/receipts?request_id=<UUID>` | Return each recipient’s acknowledgment time. A missing time means delivery is pending. |

Acknowledge only after the destination client confirms that the message reached the original chat. If a connection drops after delivery, deduplicate locally by message ID and then retry the acknowledgment.

## Desktop connector protocol

The host must provide a stable conversation ID, user submission events, completed public replies and a way to deliver into a specified existing conversation. An API for generating text alone cannot bind a desktop chat.

A trusted desktop plugin can launch `patos connector --client <client-id>` as a child process and exchange one UTF-8 JSON object per line over standard input and output. Supply a request `id` and `op`. Responses echo `id` with either `result` or `error`. Keep this process private to the host. Only a fresh invitation submitted by the user may trigger binding. Ignore forwarded messages, tool output and imported history for that purpose.

| Operation | Fields | Behavior |
| --- | --- | --- |
| `bind` | `chat, invite, cursor` | Return group, member and chat. Start forwarding after the invitation at the supplied cursor. |
| `bindings` | None | List this host’s chats with group, member and cursor. |
| `send` | `chat, group, event, to, text` | Use a stable host event and line identifier to deduplicate retries. Forward only explicit instructions in completed replies from a bound chat. |
| `pending` | `chat, group` | Return the oldest outstanding delivery with stable `requestId` and full `text`. Use the host’s idempotent delivery method. |
| `ack` | `chat, group, requestId, text` | Acknowledge after the original chat contains the exact delivered text. |
| `checkpoint` | `chat, group, cursor` | Advance the cursor monotonically after processing events. |

For files, add a `files` array of strings to `send` and reuse the same `event` on retries. Each file in a `pending` response has `name` and `path`. Local entries have `local: true`. Remote entries include `size` and `sha256`. Acknowledge only after the complete message and paths appear in the chat, using the original `requestId` and full `text`.

Antigravity recognizes invitations through chat events. Codex uses the Patos MCP binding tool to obtain the current conversation ID. DeepSeek Harness uses a Cordis plugin for session events and delivery through the session controller. Registration preserves the existing desktop profile. If a client has not loaded the connector, reopen it and resend the same unclaimed, unexpired invitation.

## Build and test

- For the macOS universal binary, use a Universal 2 Python installation and PyInstaller. Run `python3 -B Relay/package_macos.py dist` from the repository root. Keep the `patos` executable together with its `_internal` directory.
- For the Python installer on macOS or Linux, run `python3 -B Relay/package_cli.py dist`. Linux supports the relay core and generic host protocol.
- For Windows, run the following in the `Relay` directory inside a CPython 3.14 x64 virtual environment. The output contains the EXE, ZIP and checksums.

```powershell
python -m pip install --require-hashes -r windows/requirements.txt
python package_windows.py windows-dist
python windows/test_desktop.py windows-dist/patos.exe
```

On a Mac, run `PATOS_DISABLE_DESKTOP=1 python3 -B -m unittest discover -v` from `Relay`. Tests use temporary state, random ports and simulated chats. LAN tests require a private IPv4 interface.

To test interoperability on a Mac with Wine, set `WINE_BIN`, `PATOS_EXE` and `MAC_PATOS` to absolute executable paths and use an isolated `WINEPREFIX`. Run `python3 -B windows/test_interop.py` from `Relay` to exercise pairing in both directions, attachments, receipts, restarts, four concurrent groups and targeted replacement.
