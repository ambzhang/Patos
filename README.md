<p align="center">
  <img src="docs/images/patos.png" width="96" alt="Patos">
</p>

<h1 align="center">Patos</h1>

<p align="center"><strong>简体中文</strong> · <a href="README.en.md">English</a></p>

<p align="center"><strong>让多个 Agent 分头做事，把结果带回同一处。</strong></p>
<p align="center">
  <a href="https://github.com/ambzhang/Patos/releases/latest">下载最新版</a> ·
  <a href="#桌面工作台">桌面工作台</a> ·
  <a href="#中继-cli">中继 CLI</a> ·
  <a href="docs/desktop.md">桌面指南</a> ·
  <a href="Relay/README.md">连接器与协议</a> ·
  <a href="LICENSE">MIT</a>
</p>

在 Mac 上，把一项任务交给主 Agent。它可以直接回答，也可以让多个子 Agent 同时查代码、跑测试、检查文档，等这一批都返回后，再给你一份汇总。

已经在不同的桌面客户端里工作？用独立的 **Patos Relay CLI** 把已有对话连起来。同一台电脑可以传文件路径，局域网里的 Mac 和 Windows 可以互传文件与图片。单独用中继无需安装 Patos 桌面端。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/workspace-dark.png">
  <img src="docs/images/workspace-light.png" alt="Patos 示例项目。左侧切换项目，中间查看任务与最终答复，右侧管理主 Agent 和子 Agent。" width="100%">
</picture>

## 从这里开始

**下载 v0.8.21**　[Mac 桌面版](https://github.com/ambzhang/Patos/releases/download/v0.8.21/Patos-0.8.21-macOS-universal2.zip) · [Mac 中继 CLI](https://github.com/ambzhang/Patos/releases/download/v0.8.21/Patos-Relay-CLI-0.8.21-macOS-universal2.tar.gz) · [Windows 中继 CLI](https://github.com/ambzhang/Patos/releases/download/v0.8.21/Patos-Relay-CLI-0.8.21-Windows-x64.zip) · [SHA-256 校验](https://github.com/ambzhang/Patos/releases/download/v0.8.21/SHA256SUMS.txt)

Mac 版支持 Intel 和 Apple 芯片，使用临时签名，未经 Apple 公证。Windows 版为 x64，未签名。[发行说明](https://github.com/ambzhang/Patos/releases/tag/v0.8.21)包含验证范围和安装提示。

| 想做什么 | 使用哪个版本 | 第一步 |
| --- | --- | --- |
| 给多个 Agent 分工，最后只看一份结果 | macOS 13+ 桌面端，Intel 和 Apple 芯片 | 解压并打开 Patos → 设置 → Agent 连接配置 |
| 让同一台 Mac 上的两个已有对话互通 | 桌面端内置中继或 [macOS 独立 CLI](Relay/macos/README.md) | 安装命令行工具，运行 `patos start -n 2` |
| 从 Mac 发给 Windows，或从 Windows 发回 Mac | 两台电脑各安装对应的 CLI，支持 [Windows 10/11 x64](Relay/windows/README.md) | 只在一台电脑建组，分别把邀请发到两个对话 |

## 桌面工作台

**举个例子**，你要排查一次导出失败。让一个子 Agent 阅读导出逻辑，另一个根据日志找复现条件。主 Agent 可以分别提供相关上下文，等两边完成后，再把根因、证据和修复建议整理到一条答复中。某个子任务受阻时，原因也会回传。

| 区域 | 可以做什么 |
| --- | --- |
| 左侧 · 项目 | 按项目保留对话、协作配置和资料。绿点标记有新结果的项目，点击查看后消失。 |
| 中间 · 对话 | 查看 Markdown 表格、代码和引用。文件名保留在原句中，单击打开，右键在 Finder 定位。按回车发送，按 ⌘ + 回车换行。 |
| 右侧 · 协作面板 | 添加或调整 Agent，切换到执行过程，查看每轮的分派和工具调用。面板和项目资料都可折叠。 |

<details>
<summary>查看展开的执行过程和深色界面</summary>

![展开执行过程，查看每一步由谁完成](docs/images/execution.png)

![深色模式下的协作工作台](docs/images/workspace-dark.png)

截图来自 0.8.14 和 0.8.17 的示例项目。

</details>

### 分工和权限

- **同批并行**。每个项目最多配置 12 个子 Agent。主 Agent 按任务选择参与者，分派所需上下文。上传的附件默认只给主 Agent，你可以逐项允许转交。
- **按角色选模型**。可选 Codex、Antigravity、Claude Code、WorkBuddy Code、Qwen Code、DeepSeek、Kimi Code、GLM 和 MiniMax。CLI 和直连 API 分开保存模型和会话。具体登录方式、网关和限制见[桌面指南](docs/desktop.md)。
- **可选的电脑控制**。在设置中开启后对所有对话生效。主 Agent 可以读取窗口、点击和输入，小鸭子指针标记操作位置，菜单栏可停止。需要 macOS 辅助功能权限。macOS 14+ 可另行授权屏幕录制，让支持图像的主 Agent 查看目标窗口。

> [!IMPORTANT]
> 新 Agent 默认使用「工作区编辑」，审批默认「自动授权」。只想审阅代码时，先在协作设置选择「只读」，也可以在输入框下方改为「弹窗询问」。不同提供方可用的审批能力有差异。

## 中继 CLI

**保留原来的桌面对话**。例如，Mac 上的 Agent 负责修复，Windows 上的 Agent 在原对话里验证并回传截图。绑定完成后，可以直接在任一对话交代任务，连接器负责传递指定的协作内容，普通回复留在原处。

### 1. 安装一次

先打开并初始化要联动的桌面客户端。每台参与的电脑选择一种方式即可。

- **已有 Patos**，把应用放到长期使用的位置，在「设置 → 命令行工具」点「安装命令行工具」。在同一页填写中继名称、选择人数并启动。通过「查看邀请」切换组，逐份复制邀请。
- **独立 macOS 二进制包**，解压后进入目录运行 `./install.sh`。保留 `patos` 和同级的 `_internal`。如果终端找不到命令，可运行 `export PATH="$HOME/.local/bin:$PATH"`。
- **独立 Windows x64 包**，解压后双击 `install.cmd`，也可在 PowerShell 运行 `.\patos.exe install`。安装后重开终端。

独立二进制包已包含 Python 运行时。首次安装或更新后，请重开 Agent 客户端加载连接器。已接入的客户端包括 Codex、Antigravity 和 DeepSeek Harness，取决于本机客户端版本与插件能力。**能调用模型 API 并不代表能写入现有桌面对话**。其他客户端可接入[通用桌面连接器](Relay/README.md#通用桌面连接器)。

### 2. 在一台电脑上创建协作组

```sh
patos start -n 2
```

1. 终端会打印两份邀请原文。分别把每份完整原文单独发给一个已有桌面对话，不要在前面加说明。邀请仅交给指定对话，首次绑定有效期为 24 小时。
2. 在发起端运行 `patos relay bindings` 查看两名成员是否都已绑定。接收端无需重复建组，Agent 无需运行 CLI。
3. 在第一个对话里说「请把修复方案和测试包发给 Agent 2，请它在 Windows 验证并把截图发回来。」发送与接收按邀请约定进行，无需逐条手动转述。

### 查看发送与送达状态

```sh
patos relay receipts
patos relay receipts -p 设计
patos relay receipts --json
```

按时间列出最近 100 条状态，不显示正文或邀请码。在建组电脑上用 `-p` 按组名查看。在加入端直接运行第一条命令，可查看本机成员发出的消息，远端组显示组 ID。

- **已发送**表示中继已入队。**已提交**表示客户端已接受请求。**已送达**表示目标对话已确认收到，Agent 可能仍在处理，也可能无需回复。
- 桌面命令明确失败时，Patos 分别等待 2、8、30 秒，最多重试三次。超时或结果不确定时保留待确认状态，避免重复提交。等待 30 秒后，后续消息可继续投递。
- 从 0.8.21 起，反重力长回复被截断时，连接器只核对当前新步骤对应的完整记录。若 30 秒内仍无法核对，状态显示「记录不完整 · 未转发」。确认后可请发送方单独重发该条。

升级时两端安装新版，运行 `patos start` 并重开 Agent 客户端。保留已有绑定和读取位置，不回放历史消息。已有组无需重新执行 `start -n`，同名建组会替换绑定。

### 同时运行多个中继组（0.8.20 起）

```sh
patos start -n 2 -p 设计
patos start -n 3 -p 研发
patos relay list
patos relay bindings -p 设计
patos relay current -p 研发
```

在发起端运行以上命令，接收端只需安装连接器。将两份设计组邀请和三份研发组邀请分别发到五个桌面对话。每个对话同时绑定一个成员。两个组都可以有 `agent-1`，消息、回执和附件按组隔离。`relay list` 显示本机创建的组和绑定人数。`current` 会输出完整邀请，请勿公开分享。

**同名会重建。** 省略 `-p` 使用 `default`，升级前的组也归入 `default`。重建只使同名组的旧邀请、绑定和待投递消息失效。只恢复服务用 `patos start`。用 `patos relay close -p 设计` 解散设计组，或用 `patos relay stop` 暂停整个服务并保留全部组。

**0.8.21 联测范围**　同一台 Intel Mac 上运行 macOS 原生 CLI 和 Wine 11.0 下的 Windows x64 EXE，通过私有 IPv4 网卡连接，使用独立端口、数据目录和模拟对话。两端各建两个组，四组共 10 个对话同时在线。8 份同名附件经双向发送和重启后逐一校验通过。各端分别重建或解散一组后，其余两组仍可收发。此次未使用两台物理电脑或原生 Windows。

### 3. 查看状态与传文件

| 命令 | 用途 |
| --- | --- |
| `patos start` | 在后台启动或恢复中继，保留所有组 |
| `patos start -n 3` | 新建三人组，人数支持 2 至 32 |
| `patos relay bindings` | 核对绑定、待确认投递和近期附件错误 |
| `patos relay status` | 查看本机服务状态 |
| `patos relay setup` | 为新装的客户端注册连接器，保留所有组 |
| `patos relay stop` / `patos relay restart` | 停止或重启后台服务 |

**同机**使用同一用户、同一中继时，只传原路径。收件方需要读取权限，文件移动后旧路径会失效。

**跨机**需要双方处在可互访的私有 IPv4 网段。发起端保持在线，默认使用 TCP 7778。先确认邀请提示「局域网中继」。连接器校验证书指纹，按块续传并校验文件，接收端保存在用户主目录的 `Patos/Inbox`。每次最多 16 个文件，单个不超过 256 MiB，合计不超过 512 MiB。详见[文件传输与网络排查](Relay/README.md#局域网互通)。

## 从源码构建

### macOS 桌面端

准备 Xcode 或含 Swift 编译器的命令行工具，以及 Python 3.9+。桌面端内置中继使用 `/usr/bin/python3`。模型服务需使用自己的账号或 API 密钥。

```sh
git clone https://github.com/ambzhang/Patos.git
cd Patos
./build.sh --check
./build.sh
open build/Patos.app
```

产物同时包含 x86_64 和 arm64，使用本地临时签名，未经 Apple 公证。性能测试见[多项目回归](Checks/ProjectPerformance/README.md)。

### 独立中继

在 macOS 或 Linux 上，有 Python 3.9+ 时可直接从仓库根目录启动中继核心。Linux 上接入桌面对话需要相应的宿主连接器。

```sh
./Relay/patos --version
./Relay/patos start
```

在 macOS 上，可用下列命令运行隔离测试。没有可用的私有 IPv4 网卡时，部分局域网测试会跳过。

```sh
(cd Relay && PATOS_DISABLE_DESKTOP=1 python3 -B -m unittest discover -v)
```

[源码版安装](Relay/standalone/README.md) · [构建 macOS 和 Windows 二进制包](Relay/README.md) · [中继协议](Relay/README.md#本机连接器接口)

## 数据与许可

项目记录保存在 `~/Library/Application Support/Patos`。直连 API 的密钥保存在 macOS 钥匙串，各 CLI 管理自己的登录状态。任务内容、获准的附件或窗口截图可能发送给你选择的模型服务。提交问题时，请先移除邀请码、凭据、私人路径和真实对话。

Patos 按 [MIT License](LICENSE) 开源。发行包所含的第三方组件各自遵循随附许可。
