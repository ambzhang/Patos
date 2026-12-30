# Patos desktop guide

[简体中文](desktop.md) · **English** · [Project home](../README.en.md) · [Relay CLI](../Relay/README.en.md)

Patos runs on macOS 13 or later. The controls in v0.8.21 are in Chinese. This guide includes their on-screen labels.

## Create a project and choose a team

1. Click 新建项目 in the left sidebar and open 协作设置 (collaboration settings). Choose a provider, model, session and access level for the lead and each subagent. A project supports up to 12 subagents. You can also use the lead on its own.
2. Under 设置 → Agent 连接配置 (Settings → Agent connections), sign in to the CLI or set up a direct API connection. When using a CLI, install the version for your Mac’s architecture. Click 一键登录 where available. A green check next to the provider confirms sign-in.
3. Select a model from the provider’s catalog or common aliases. If loading fails, Patos displays the last successful list. Refresh or enter a model ID manually. 服务默认模型 delegates the choice to the CLI.
4. Leave the session ID blank to create a new session on the first run. To resume a session, supply an ID the chosen CLI can reopen. CLI and direct API connections remember their models and sessions separately.
5. Click an agent’s avatar in the right panel to choose an icon and color or import a local image. The lead’s avatar marks assignments and the final reply.

To delete a project, right-click its name and choose 删除项目… or use the trash button beside 项目 for the current project.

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

## Connect a provider

| Provider | How the CLI connects |
| --- | --- |
| Codex | Uses `codex app-server` for project sessions and approvals. |
| Antigravity | Uses `agy acp` for actions and approvals. |
| Claude Code | Uses the `claude` headless JSON stream for models, images, session resumption and activity. Read-only and workspace editing modes are available. Interactive Claude approval prompts are not integrated in this version. |
| Qwen Code and WorkBuddy Code | Use the ACP interfaces of `qwen` and `codebuddy` respectively. Their modes and approval requests govern access. |
| DeepSeek | Runs as a custom provider through Codex CLI. Set a key in Agent connections or use `DEEPSEEK_API_KEY`. Patos passes configuration to a separate process and leaves your Codex configuration intact. |
| Kimi Code | Uses `kimi acp`. |
| GLM and MiniMax | Use `claude` with the respective provider’s compatible gateway. |

Direct API mode supports OpenAI Chat Completions and Anthropic Messages. WorkBuddy requires a compatible gateway for direct access. API keys are stored in macOS Keychain. Direct API sessions keep a limited conversation history locally and can include images when the chosen provider supports them. CLI sessions are managed by the provider’s tool.

### Check a connection

**快速检测 (quick check)** checks services and model catalogs in parallel, once per provider. It does not wait for a generated reply. With a ChatGPT login, Codex also checks the quota endpoint. Some login methods can only verify a local catalog. A green check on the agent card marks a successful check.

**实测回包 (test a reply)** opens a separate short conversation without project data. It tests each distinct provider, model and access configuration, up to three concurrently. Timing includes generation. This check leaves existing conversations alone and does not test write access.

## Permissions and approvals

New agents default to 工作区编辑 (workspace editing). Select a shared working directory in 协作设置. For a review, choose 只读 (read-only). Codex uses its corresponding sandbox. Antigravity uses planning and sandbox restrictions for read-only work and its workspace editing mode for edits.

The 授权 menu below the composer controls approvals for the team. 自动授权 (automatic approval) is the default. Patos answers supported approval requests and records them in the activity log. Choose 弹窗询问 (ask first) to inspect requests individually. The operating system and provider still enforce access restrictions. If an action is denied, check the activity log for the reason.

## Send a task and read the result

- Paste screenshots or files from Finder, or click 添加附件. A message accepts up to six attachments of up to 12 MB each. Patos sends images as PNG, includes excerpts from text and searchable PDFs, and supplies local copy paths for other files. Only the lead receives attachments by default. Allow sharing for each file you want to delegate. Keep reusable reference text under 项目资料 (project materials).
- Press Return to send and ⌘ Return for a new line. The lead may answer directly or select agents for a batch. Subagents work in parallel and return results or reasons they were blocked. The lead waits for the batch and produces one summary.
- Expand 执行过程 to inspect assignments and tool calls. The active turn opens by default. Past turns start collapsed. The right panel groups the timeline by the original request, newest first. Expanded logs show 12 steps per page. Project data and the latest 400 activity entries are stored in `~/Library/Application Support/Patos/projects.json`.
- 本轮已完成 means the lead finished the turn. If notifications are enabled, macOS also alerts you. A green dot marks an unread result. Click the project, its conversation or its collaboration panel to clear it. Sending another task clears the last completion message.

### Read and open files

Messages render Markdown headings, lists, quotes, tables, bold text and code blocks. 复制消息 copies the Markdown source. Hover over an inline filename to see its full path, click to open it with the default app or right-click to reveal it in Finder. If a file moved or became inaccessible, Patos shows the affected path. Uploaded attachments have the same open and reveal actions.

### Appearance

Under 外观与主题, choose system, light or dark mode. The default uses silver-gray with cobalt selections. Other palettes include muted blue, sage, dusty rose, oatmeal and gray-purple. Your choices persist across launches. User messages appear on the right and agents on the left. Both use the same translucent bubbles. Reduce Transparency and Increase Contrast switch the bubbles to a solid fill.

## Connect existing desktop chats

Opening Patos starts the local relay. In 设置 → 命令行工具, click 安装命令行工具. Choose 2 to 32 members and click 一键启动, then 复制原文 for each invitation. Alternatively, run `patos start -n 2` for two chats or `patos relay pair "Agent A" "Agent B"` for custom names. Use 中继名称 to name groups and 查看邀请 to switch between them. From 0.8.21, run `patos start -n 2 -p design` and `patos start -n 3 -p engineering` together. Use a different chat for each member. Omitting `-p` selects `default`. Reusing a name invalidates only that group’s invitations, bindings and queued messages. Use `patos relay list` to list groups, `patos relay bindings -p design` to check bindings, `patos relay current -p design` to see invitations, and `patos relay close -p design` to disband only that group.

Use one host. If chats are on different machines, install a relay on both, restart the clients and confirm the host shows 局域网中继. Send each complete, unchanged invitation to its intended conversation. Check `patos relay bindings` for confirmation. The host must remain online. See [LAN setup](../Relay/README.en.md#lan-setup) and [Windows installation](../Relay/windows/README.en.md).

Use 中继工具 at the bottom of the right panel to pair two chats, copy instructions or open the log. The app and CLI use the same relay. Run `patos relay status` to check it or `patos relay usage` for help. The default startup log is `~/.local/state/patos/relay/RelayUsage.md`.

Version 0.8.21 supports files and images between Macs and Windows PCs. Chats sharing a user and local relay can pass paths directly. Across computers, the receiving relay verifies the files and saves them in `Patos/Inbox` under the user’s home directory. See [file transfer limits](../Relay/README.en.md#files-and-images).

## Computer control

In 设置 → 电脑控制, grant macOS Accessibility access and enable the global switch. It applies to all chats. The lead can inspect a target window, click controls, scroll, drag and type. Patos can restore a minimized window and focus it for keyboard input. The duck’s lightsaber tip marks the last action. A small preview at the top right shows the target window. Choose Patos 控制中 in the menu bar to stop the current run.

On macOS 14+, optional Screen Recording permission lets Patos send a target window capture to a lead that accepts images. Window controls and pixels correspond to the window when inspected. Inspect it again after moving it. With Codex CLI as the lead, Patos prefers local MCP for desktop actions within the model turn. It registers those tools only when enabled and authorized.

## Build and test

From the repository root, `./build.sh` builds `build/Patos.app` for Intel and Apple silicon. This ad hoc signed build has no Apple notarization.

| Command | Coverage |
| --- | --- |
| `./build.sh --check` | Delegation, selective context, project migration, CLI parsing, paginated logs, merged streaming previews, final refresh and long protocol lines. |
| `./build.sh --check-performance` | Real chat and sidebar layout, three simulated agents, 7,200 text fragments and 480 tool events. Runs in a temporary project without a login or network. |
| `./build.sh --check --live` | Live collaboration with two installed CLIs. |
| `./build.sh --check --approvals` | Real approval requests and confirmation that a denied file creation leaves no file. |

The live checks use temporary directories without project data. Set `PATOS_SMOKE_CODEX` and `PATOS_SMOKE_AGY` to the executable paths. See the [multi-project regression guide](../Checks/ProjectPerformance/README.en.md).

[Codex CLI](https://developers.openai.com/codex/cli/) · [Codex App Server](https://developers.openai.com/codex/app-server/) · [Antigravity headless mode](https://antigravity.google/docs/cli/headless/) · [Antigravity ACP](https://antigravity.google/docs/cli/acp/) · [macos_ui layout reference](https://github.com/macosui/macos_ui)
