# Patos Relay CLI from source

[简体中文](README.md) · **English**

This edition uses Python 3.9+ on macOS or Linux. Installation is per user and requires no administrator privileges or third-party Python packages.

## Build and install

From the root of the v0.8.21 repository, run these commands. If you already have the source installer archive, start with extraction.

```sh
python3 -B Relay/package_cli.py dist
tar -xzf dist/Patos-Relay-CLI-0.8.21.tar.gz
cd Patos-Relay-CLI-0.8.21
./install.sh
~/.local/bin/patos --version
```

If needed, run `export PATH="$HOME/.local/bin:$PATH"`. To preserve an existing `patos` command, install with `./install.sh --command patos-relay` and use `patos-relay` below. When moving from the desktop app, run `patos relay restart` with the new CLI to start the background service from the standalone installation. Creating a new group migrates recognized Patos connector configurations.

On Linux, the relay core and generic connector are available. A desktop host must implement the [connector protocol](https://github.com/ambzhang/Patos/blob/main/Relay/README.en.md#desktop-connector-protocol) using `patos connector --client <client-id>`. The Python installer supports automatic desktop registration on macOS.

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

## Pair existing chats

1. Open and initialize each desktop client before setup. Restart clients after an installation or upgrade. On macOS, Patos can register connectors for Codex, Antigravity and DeepSeek Harness. Availability depends on the client version.
2. Install the relay on each participating computer. On **one computer only**, run `patos start -n 2`. For three participants, use `patos start -n 3` instead.
3. For a LAN group, look for 局域网中继 and two invitations starting with `PATOS-INVITE L1-` for a two-person group. Send each complete invitation to a different chat as a single user message. Do not translate it or add a preface. Only the intended chat should receive it. The invitation can be claimed within 24 hours.
4. Check `patos relay bindings` on the host. After both clients confirm, give the task in either chat. If the connector is missing, restart the client and resend the same unclaimed invitation before it expires.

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

Your chat history stays in the client. Check it with `patos relay status` and stop it with `patos relay stop`. Closing the terminal leaves the service running.

## LAN setup

Keep the host online. Use a shared, reachable private IPv4 subnet over Wi-Fi or Ethernet. Allow local network access and incoming connections to the host on your trusted network if prompted. TCP 7778 is the default. The management API listens only on `127.0.0.1:7778`. The separate TLS listener verifies the host against the certificate fingerprint in the invitation.

If you see 仅限本机 (local only), check the interface, firewall and wireless client isolation. On a machine with multiple interfaces, use your actual local address in place of the example in `PATOS_LAN_IP=192.168.1.20 patos start -n 2`. For local chats only, use `PATOS_LAN_IP=off patos start -n 2`. A change to the host’s IP requires fresh invitations.

## Files and images

Use version 0.8.21 on both ends and restart the desktop clients. Once paired, ask an agent to send specific files, for example “Send the diagram and report to Agent 2 for review.”

- On the same computer, chats using the same user account and relay share the original path. The recipient needs permission to open that file. If the sender moves or deletes it, the path stops working.
- Across computers, the sending agent needs local file access. It puts authorized files under `Patos/Outbox/<group>/<member>/` in the user’s home directory. Only explicitly listed regular files are transferred. Patos saves verified copies under `Patos/Inbox` in the receiving user’s home directory and delivers their local paths to the chat. The recipient’s client determines whether it can open them. Patos never runs incoming files.
- Send up to 16 files per message. For transfers between computers the limits are 256 MiB per file, 512 MiB per message and 2 GiB of incomplete transfers per group on the host. Interrupted transfers resume from saved chunks. Keep originals until delivery is confirmed. Run `patos relay bindings` to check recent attachment errors.
