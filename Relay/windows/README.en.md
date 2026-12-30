# Patos Relay CLI for Windows x64

[简体中文](README.md) · **English**

Use the [Windows x64 ZIP](https://github.com/ambzhang/Patos/releases/download/v0.8.21/Patos-Relay-CLI-0.8.21-Windows-x64.zip) on 64-bit Windows 10 or 11. It includes Python and works independently of the Mac app. Either a Windows PC or a Mac can host the group.

## Install

1. Open the desktop clients you want to connect and complete their initial setup.
2. Extract the ZIP. Double-click `install.cmd` or run `.\patos.exe install` in PowerShell from the extracted folder. If you only have the EXE, double-click it and press Y. The installer places the program in `%LOCALAPPDATA%\Programs\Patos Relay\bin`, adds it to your user Path and registers available connectors.
3. Restart the desktop clients and terminal. If you install another client later, run `patos relay setup` to register it without replacing your group.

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

## Pair two existing chats

Run `patos start -n 2` on **one computer only**. Look for 局域网中继 and two invitations beginning with `PATOS-INVITE L1-`. Send each complete invitation to a different chat as one message. Keep the text unchanged and share it only with the intended chat. The first binding must happen within 24 hours. The receiving computer joins without a second group, address or API key.

Run `patos relay bindings` on the host. Once both chats are bound, give the task in either chat. The connector forwards explicitly addressed messages. Other replies stay in their original conversations. The host must remain online, but you can close the terminal.

## Run multiple groups

Upgrade both machines to 0.8.21 and restart the desktop clients. Run these commands on the host only.

```sh
patos start -n 2 -p design
patos start -n 3 -p engineering
patos relay list
```

Send the five invitations to five different chats. Both groups can work at once. Use `-n` for the number of members (2–32) and `-p` for the group name. Omitting the name uses `default`, which also holds your group after an upgrade.

- `patos relay bindings -p design` shows bindings and pending deliveries.
- `patos relay current -p design` prints the original invitations. Share each one only with its intended recipient.
- `patos relay close -p design` disbands the design group while engineering stays online.

**Reusing a name invalidates only that group’s previous invitations, bindings and queued messages.** Run `patos start` without a count to resume all groups.

Run `patos relay status` to check the service or `patos relay stop` to stop it.

## Troubleshooting

- Connect both computers to the same reachable private IPv4 subnet. Allow TCP 7778 on trusted private networks only. There is no need to forward the port to the internet.
- If the output says 仅限本机 (local only), check the adapter, Wi-Fi isolation and firewall. With multiple adapters, set `$env:PATOS_LAN_IP="192.168.1.20"` in PowerShell using the host’s actual local address before creating the group. A changed host IP requires new invitations.
- Codex requires MCP and a local desktop runtime with queue support. Antigravity uses a plugin, sidecar and `agentapi.exe`. DeepSeek Harness uses the local desktop profile. Client versions and install locations matter. A model API alone cannot deliver into an existing conversation. Other hosts can implement `patos connector --client <client-id>`.
- Keep the state directory `%LOCALAPPDATA%\patos\relay` and sensitive logs private. The relay checks the host certificate against the invitation fingerprint. The management interface stays local.

## Files and images

Use version 0.8.21 on both ends and restart the desktop clients. Once paired, ask an agent to send specific files, for example “Send the diagram and report to Agent 2 for review.”

- On the same computer, chats using the same user account and relay share the original path. The recipient needs permission to open that file. If the sender moves or deletes it, the path stops working.
- Across computers, the sending agent needs local file access. It puts authorized files under `Patos/Outbox/<group>/<member>/` in the user’s home directory. Only explicitly listed regular files are transferred. Patos saves verified copies under `Patos/Inbox` in the receiving user’s home directory and delivers their local paths to the chat. The recipient’s client determines whether it can open them. Patos never runs incoming files.
- Send up to 16 files per message. For transfers between computers the limits are 256 MiB per file, 512 MiB per message and 2 GiB of incomplete transfers per group on the host. Interrupted transfers resume from saved chunks. Keep originals until delivery is confirmed. Run `patos relay bindings` to check recent attachment errors.
