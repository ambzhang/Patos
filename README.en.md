<p align="center">
  <img src="docs/images/patos.png" width="96" alt="Patos">
</p>

<h1 align="center">Patos</h1>

<p align="center"><a href="README.md">简体中文</a> · <strong>English</strong></p>

<p align="center"><strong>Give several agents one task. Get one answer back.</strong></p>
<p align="center">
  <a href="https://github.com/ambzhang/Patos/releases/latest">Latest release</a> ·
  <a href="#desktop-workspace">Desktop workspace</a> ·
  <a href="#relay-cli">Relay CLI</a> ·
  <a href="docs/desktop.en.md">Desktop guide</a> ·
  <a href="Relay/README.en.md">Connectors and protocol</a> ·
  <a href="LICENSE">MIT</a>
</p>

On a Mac, give a task to the lead agent. It can answer directly or ask other agents to review code, run tests and check documentation in parallel. Once everyone in the batch reports back, the lead combines their findings into a single reply.

Already working in separate desktop chats? **Patos Relay CLI** connects those conversations. Agents on one computer can share a path. Macs and Windows PCs on the same local network can exchange files and images. The relay works independently of the Patos desktop app.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/workspace-dark-en.png">
  <img src="docs/images/workspace-light-en.png" alt="Patos sample project with a project list on the left, a task and a final answer in the center, and the agent team on the right." width="100%">
</picture>

## Get started

**Download v0.8.21** · [Mac desktop](https://github.com/ambzhang/Patos/releases/download/v0.8.21/Patos-0.8.21-macOS-universal2.zip) · [Mac Relay CLI](https://github.com/ambzhang/Patos/releases/download/v0.8.21/Patos-Relay-CLI-0.8.21-macOS-universal2.tar.gz) · [Windows Relay CLI](https://github.com/ambzhang/Patos/releases/download/v0.8.21/Patos-Relay-CLI-0.8.21-Windows-x64.zip) · [SHA-256 checksums](https://github.com/ambzhang/Patos/releases/download/v0.8.21/SHA256SUMS.txt)

The Mac builds support Intel and Apple silicon. They use ad hoc signatures and have not been notarized by Apple. The Windows x64 executable is unsigned. See the [release notes](https://github.com/ambzhang/Patos/releases/tag/v0.8.21) for installation and test coverage.

| Goal | What to install | First step |
| --- | --- | --- |
| Split a task across agents and get one report | Patos desktop for macOS 13+ | Unzip the app and open Settings → Agent connections (设置 → Agent 连接配置). |
| Link two existing chats on a Mac | Built-in relay or [standalone Mac CLI](Relay/macos/README.en.md) | Install the command-line tool and run `patos start -n 2`. |
| Exchange messages between Mac and Windows | A relay on each machine, including the [Windows 10/11 x64 CLI](Relay/windows/README.en.md) | Create a group on one computer and send one invitation to each chat. |

The English previews use sample data. Version 0.8.21 ships with a Chinese interface and Chinese invitations. The [desktop guide](docs/desktop.en.md) pairs English instructions with the labels in that release.

## Desktop workspace

Suppose an export fails. One agent can trace the export code while another looks through logs for the conditions that trigger the failure. The lead can give each agent the context it needs, then bring the evidence, likely cause and proposed fix together. If an agent gets stuck, the lead gets the reason too.

| Area | What you can do |
| --- | --- |
| Projects on the left | Keep separate conversations, team settings and reference material. A green dot marks a new result and clears when you view it. |
| Conversation in the center | Read Markdown tables, code and quotes. Click an inline filename to open it or right-click to reveal it in Finder. Return sends a message and ⌘ Return adds a line break. |
| Collaboration panel on the right | Add and configure agents, inspect assignments and tool calls, or collapse the panel and project materials. |

<details>
<summary>See an expanded activity log and the dark theme</summary>

![The expanded activity log shows the agent responsible for each step](docs/images/execution-en.png)

![Patos desktop workspace in dark mode](docs/images/workspace-dark-en.png)

These previews were rendered in a development build of the Patos desktop app.

</details>

### Agents and permissions

- **Run a batch in parallel.** Configure up to 12 subagents per project. The lead selects participants and shares relevant context. Only the lead receives attachments by default. You can allow delegation for individual files.
- **Choose a model for each role.** Patos supports Codex, Antigravity, Claude Code, WorkBuddy Code, Qwen Code, DeepSeek, Kimi Code, GLM and MiniMax. CLI and direct API connections keep separate models and sessions. The [desktop guide](docs/desktop.en.md) covers sign-in, gateways and provider limitations.
- **Enable computer control when needed.** This setting applies across chats. With macOS Accessibility permission, the lead can inspect windows, click and type. A duck pointer marks its actions. Stop a run from the menu bar. On macOS 14+, Screen Recording permission also lets a vision-capable lead see the target window.

> [!IMPORTANT]
> New agents default to workspace editing (工作区编辑) and automatic approval (自动授权). For review tasks, choose read-only (只读) in the collaboration settings. To review requests individually, choose ask first (弹窗询问) below the message box. Approval support varies by provider.

## Relay CLI

**Work in your existing chats.** An agent on a Mac can prepare a fix and ask a second agent on Windows to verify it and send back a screenshot. Once the chats are paired, give the task in either conversation. Connectors forward messages designated for the group. Ordinary replies stay in their original chats.

### 1. Install once per computer

Open and initialize the desktop clients you want to connect. Choose one installation method on each computer.

- **Patos desktop** — Move the app to its permanent location. Open Settings → Command-line tools (设置 → 命令行工具) and click 安装命令行工具. Enter the group name and size, then start it. Use 查看邀请 to switch between groups and copy invitations.
- **Standalone macOS CLI** — Extract the archive and run `./install.sh` in the extracted folder. Keep `patos` and `_internal` together. If the shell cannot find the command, run `export PATH="$HOME/.local/bin:$PATH"`.
- **Standalone Windows x64 CLI** — Extract the ZIP, then double-click `install.cmd` or run `.\patos.exe install` in PowerShell. Reopen the terminal.

Both standalone binary packages include Python. Restart the agent clients after installation or upgrade to load the connectors. Patos provides connectors for Codex, Antigravity and DeepSeek Harness. Compatibility depends on the installed version and plugin support. To deliver a message to an existing chat, the client must expose a conversation interface. Other clients can implement the [desktop connector protocol](Relay/README.en.md#desktop-connector-protocol).

### 2. Create the group on one computer

```sh
patos start -n 2
```

1. The terminal prints two invitations. Send each complete invitation as a separate message to its intended chat. Keep the original text intact, without a preface or translation. Each invitation is valid for the first 24 hours until claimed.
2. On the host, run `patos relay bindings` to confirm that both chats are bound. The receiving computer joins automatically. Neither agent needs to run the CLI.
3. In the first chat, try “Send the proposed fix and test build to Agent 2. Ask them to verify it on Windows and send a screenshot back.” The agents can continue exchanging task updates without you relaying each turn.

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

**0.8.21 test coverage**　The native macOS CLI and the Windows x64 EXE under Wine 11.0 ran on one Intel Mac. They used a private IPv4 interface, separate ports and data directories, and simulated chats. Each side hosted two groups, for 10 chats across four concurrent groups. Eight same-name files passed content checks after bidirectional transfers and restarts. Replacing one group and closing another left both remaining groups working. This test did not use two physical computers or native Windows.

### 3. Check status and share files

| Command | Purpose |
| --- | --- |
| `patos start` | Start or resume the background service and keep all groups. |
| `patos start -n 3` | Create a new three-member group. Counts from 2 to 32 are supported. |
| `patos relay bindings` | Check bindings, outstanding deliveries and recent file errors. |
| `patos relay status` | Check the local service. |
| `patos relay setup` | Register newly installed clients without replacing the group. |
| `patos relay stop` / `patos relay restart` | Stop or restart the service. |

**On one computer**, chats using the same user account and relay share the original path. The recipient needs read access. Moving the file breaks the link.

**Across computers**, use the same reachable private IPv4 subnet and keep the host online. The default port is TCP 7778. Check for 局域网中继 in the invitation output. The relay verifies the certificate fingerprint, resumes interrupted transfers in chunks and checks the files before saving them under `Patos/Inbox` in the recipient’s home directory. Each message can carry up to 16 files, 256 MiB per file and 512 MiB in total. See [LAN setup and troubleshooting](Relay/README.en.md#lan-setup).

## Build from source

### macOS desktop

Install Xcode or the Command Line Tools with Swift, plus Python 3.9+. The built-in relay uses `/usr/bin/python3`. Use your own sign-in or API key for each model service.

```sh
git clone https://github.com/ambzhang/Patos.git
cd Patos
./build.sh --check
./build.sh
open build/Patos.app
```

The app contains x86_64 and arm64 slices and uses an ad hoc signature. See [multi-project performance tests](Checks/ProjectPerformance/README.en.md).

### Standalone relay

With Python 3.9+ on macOS or Linux, run the relay core from the repository root. Desktop chats on Linux need a compatible host connector.

```sh
./Relay/patos --version
./Relay/patos start
```

To run isolated tests on a Mac, use the command below. Some LAN tests skip when no private IPv4 interface is available.

```sh
(cd Relay && PATOS_DISABLE_DESKTOP=1 python3 -B -m unittest discover -v)
```

[Source installer](Relay/standalone/README.en.md) · [Build the Mac and Windows binaries](Relay/README.en.md) · [Relay API](Relay/README.en.md#local-connector-api)

## Data and license

Patos stores projects in `~/Library/Application Support/Patos` and direct API keys in macOS Keychain. Each CLI manages its own sign-in. Tasks, authorized attachments and window captures may be sent to the model service you choose. Remove invitations, credentials, personal paths and private conversations before filing an issue.

Patos is available under the [MIT License](LICENSE). Bundled third-party components retain their respective licenses.
