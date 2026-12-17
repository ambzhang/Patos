# Patos Relay CLI for Windows x64

[简体中文](README.md) · **English**

Use the [Windows x64 ZIP](https://github.com/ambzhang/Patos/releases/download/v0.8.19/Patos-Relay-CLI-0.8.19-Windows-x64.zip) on 64-bit Windows 10 or 11. It includes Python and works independently of the Mac app. Either a Windows PC or a Mac can host the group.

## Install

1. Open the desktop clients you want to connect and complete their initial setup.
2. Extract the ZIP. Double-click `install.cmd` or run `.\patos.exe install` in PowerShell from the extracted folder. If you only have the EXE, double-click it and press Y. The installer places the program in `%LOCALAPPDATA%\Programs\Patos Relay\bin`, adds it to your user Path and registers available connectors.
3. Restart the desktop clients and terminal. If you install another client later, run `patos relay setup` to register it without replacing your group.

## Pair two existing chats

Run `patos start -n 2` on **one computer only**. Look for 局域网中继 and two invitations beginning with `PATOS-INVITE L1-`. Send each complete invitation to a different chat as one message. Keep the text unchanged and share it only with the intended chat. The first binding must happen within 24 hours. The receiving computer joins without a second group, address or API key.

Run `patos relay bindings` on the host. Once both chats are bound, give the task in either chat. The connector forwards explicitly addressed messages. Other replies stay in their original conversations. The host must remain online, but you can close the terminal.

**Creating a new group replaces the old one.** Previous invitations and bindings expire, and outstanding deliveries stop. Use `patos start` without a count to keep your group. Run `patos relay status` to check the service or `patos relay stop` to stop it.

## Troubleshooting

- Connect both computers to the same reachable private IPv4 subnet. Allow TCP 7778 on trusted private networks only. There is no need to forward the port to the internet.
- If the output says 仅限本机 (local only), check the adapter, Wi-Fi isolation and firewall. With multiple adapters, set `$env:PATOS_LAN_IP="192.168.1.20"` in PowerShell using the host’s actual local address before creating the group. A changed host IP requires new invitations.
- Codex requires MCP and a local desktop runtime with queue support. Antigravity uses a plugin, sidecar and `agentapi.exe`. DeepSeek Harness uses the local desktop profile. Client versions and install locations matter. A model API alone cannot deliver into an existing conversation. Other hosts can implement `patos connector --client <client-id>`.
- Keep the state directory `%LOCALAPPDATA%\patos\relay` and sensitive logs private. The relay checks the host certificate against the invitation fingerprint. The management interface stays local.

## Files and images

Use version 0.8.19 on both ends and restart the desktop clients. Once paired, ask an agent to send specific files, for example “Send the diagram and report to Agent 2 for review.”

- On the same computer, chats using the same user account and relay share the original path. The recipient needs permission to open that file. If the sender moves or deletes it, the path stops working.
- Across computers, the sending agent needs local file access. It puts authorized files under `Patos/Outbox/<group>/<member>/` in the user’s home directory. Only explicitly listed regular files are transferred. Patos saves verified copies under `Patos/Inbox` in the receiving user’s home directory and delivers their local paths to the chat. The recipient’s client determines whether it can open them. Patos never runs incoming files.
- Send up to 16 files per message. For transfers between computers the limits are 256 MiB per file, 512 MiB per message and 2 GiB of incomplete transfers per group on the host. Interrupted transfers resume from saved chunks. Keep originals until delivery is confirmed. Run `patos relay bindings` to check recent attachment errors.
