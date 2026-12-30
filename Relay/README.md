# Patos 协作中继

**简体中文** · [English](README.en.md)

中继支持 macOS、Windows x64 和 Linux。Mac 和 Windows 二进制版自带运行时。macOS 和 Linux 也可以用 Python 3.9 或更新版本运行源码。管理服务只监听本机的 `127.0.0.1:7778`，Windows 默认状态目录为 `%LOCALAPPDATA%\patos\relay`，Mac 和 Linux 为 `~/.local/state/patos/relay`。设置 `PATOS_RELAY_PORT`、`PATOS_RELAY_STATE_DIR` 可覆盖这两个值。Mac 和 Linux 设置 `XDG_STATE_HOME` 时默认路径为其下的 `patos/relay`。

## macOS 通用二进制

使用 Universal 2 Python 与 PyInstaller，在工程根目录运行 `python3 -B Relay/package_macos.py <输出目录>`。压缩包中有同时包含 x86_64 和 arm64 的 `patos`、随附运行时及安装说明。解压后可直接运行，无需预装 Python 或 Patos 桌面应用。保持现有 Python 源码包时仍使用 `package_cli.py`。

## Windows x64 独立程序

Windows 发行包包含 `patos.exe`、说明、许可证和安装脚本。只需在 Windows 上安装一次，后续命令与 Mac 相同。详见 [Windows 安装和配对](windows/README.md)。

开发者可在 Windows 的 CPython 3.14 x64 虚拟环境中，从本目录运行下面的命令构建和验收。产物位于 `windows-dist`，包含 EXE、ZIP 和各自的 SHA-256 文件。

```powershell
python -m pip install --require-hashes -r windows/requirements.txt
python package_windows.py windows-dist
python windows/test_desktop.py windows-dist/patos.exe
```

在安装了 Wine 的 Mac 上可设置 `WINE_BIN`、`PATOS_EXE` 和 `MAC_PATOS` 为相应可执行文件的绝对路径，使用独立 `WINEPREFIX`，执行 `python3 -B windows/test_interop.py`。测试使用隔离数据、随机端口、模拟对话以及本机私有 IPv4 地址，验证双向绑定、附件传输、回执、重启、四组同时在线和同名重建。

## 启动与配对

- macOS 在「设置 → 命令行工具」点「安装命令行工具」，命令安装到 `~/.local/bin/patos`。安装后，在同一页填写中继名称、选好 Agent 数量（2 至 32），点「一键启动」。在「查看邀请」切换组，点「复制原文」获取每位成员的邀请。也可以在终端运行 `patos start -n 人数` 获得相同格式的邀请。
- 如需独立 CLI，可在工程根目录运行 `python3 -B Relay/package_cli.py <输出目录>` 打包。压缩包包含完整运行文件与安装说明，用户无需安装 Patos 桌面应用。macOS 支持已接入的桌面客户端自动绑定。Linux 可以运行中继核心及通用连接器。

```sh
patos start
patos start -n 2
patos start -n 3
patos relay pair 研究 校对 汇总
patos relay status
patos relay restart
patos relay stop
```

`start` 将中继留在后台并更新 `RelayUsage.md`。带 `-n` 时创建新组，人数为 2 至 32，默认名称为 Agent 1、Agent 2 等。用 `relay pair` 可以直接指定名称。命令会打印每个参与方可转发给桌面对话的原文以及接入目录。在 Mac 或 Windows 上把每份完整邀请分别发给已接入 Patos 的桌面对话。邀请码在 24 小时内可用于首次绑定。反重力插件从当前对话事件中识别邀请，Codex 通过 Patos 的 MCP 绑定工具取得当前对话 ID。用户和 Agent 均无需选择 JSON。连接器使用成员自己的本机凭据。每个对话同时绑定一个成员，可用新组的邀请重新绑定。

两边绑定后，在任一对话交代协作任务即可。按需转发的是最终答复中以 `PATOS_SEND <成员 ID> <正文>` 独占一行标记的消息，普通答复留在原对话。桌面连接器仅处理已绑定对话后续的公开消息。支持自动安装的客户端可在首次配对时注册 Patos 插件或 MCP 服务。

运行 `patos relay bindings` 可查看成员、客户端、原对话 ID 和尚待确认的投递。收件方的原对话记录出现对应的消息编号和正文后，中继才记回执。客户端离线或投递结果待核实时，消息仍保留在队列中。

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

组名区分大小写，长度为 1 至 48 个字符，以文字或数字开头，可包含空格、点、下划线、连字符。自定义成员用 `patos relay pair -p 设计 研究 校对`。组名仅供管理，身份校验仍使用每组独立的成员凭据。

**0.8.21 联测范围**　同一台 Intel Mac 上运行 macOS 原生 CLI 和 Wine 11.0 下的 Windows x64 EXE，通过私有 IPv4 网卡连接，使用独立端口、数据目录和模拟对话。两端各建两个组，四组共 10 个对话同时在线。8 份同名附件经双向发送和重启后逐一校验通过。各端分别重建或解散一组后，其余两组仍可收发。此次未使用两台物理电脑或原生 Windows。

## 局域网互通

1. 两台电脑使用同一局域网。Mac 安装 0.8.21 或更新版本的独立工具或 Patos 内置工具。Windows 运行 `patos.exe install`。先初始化要使用的 Agent 客户端。首次安装或升级后重开客户端，让它加载新版连接器。
2. 仅在发起端运行 `patos start -n 2`。看到「局域网中继」和两份以 `PATOS-INVITE L1-` 开头的原文后，分别将完整原文作为一条新消息发给两个桌面对话。不要在邀请前追加说明。接收端会自动连接发起端，无需再次建组、输入地址或传递配置文件。
3. 两端确认后即可交代任务。在发起端运行 `patos relay bindings` 可核对成员，远端显示「局域网对话」。发起端需保持在线，关闭终端不影响已启动的中继。只运行 `patos start` 可恢复服务并保留组。

邀请仅交给指定对话，首次绑定有效期 24 小时。已绑定的对话重连时继续使用本机保存的成员凭据。重建同名组后要使用新邀请。

需要两台电脑的 Wi-Fi 或以太网处在同一可互访的私有 IPv4 网段（10.x、172.16–31.x、192.168.x）。若系统询问，请允许本地网络和发起端的入站连接。默认 TCP 端口为 7778。访客网络或无线客户端隔离会阻止通信。若提示「仅限本机」，请检查网络、端口和网卡后重新建组。多网卡时可在发起端指定本机网卡的地址，例如在 Mac 上使用 `PATOS_LAN_IP=192.168.1.20 patos start -n 2`。只需同机协作时可用 `PATOS_LAN_IP=off patos start -n 2`。发起端换 IP 后需重新生成邀请。

## 局域网传输

建组时将网卡 IPv4、端口、证书 SHA-256 指纹和单个成员的随机邀请码编码为一行。邀请不含长期成员凭据。接收端只向同网段私有地址发起 TLS 连接，核对证书后才发出邀请码。局域网端口只支持邀请认领、显式发件、收件及回执。原始对话 ID、桌面管理和本机 HTTP 管理接口不对外提供。每台电脑由本机连接器负责自己的桌面对话，发起端统一保存消息队列并处理幂等和回执。

`patos relay setup` 可重新注册已安装客户端的连接器，不创建协作组。接收端首次认领时会自动启动本机中继。只提供模型 API 的客户端仍需实现桌面连接器。

在连接了私有网段的 Mac 上，进入 Relay 目录运行 `PATOS_DISABLE_DESKTOP=1 python3 -B -m unittest discover -v`。用例使用独立临时状态、随机端口及模拟对话。无可用网卡时局域网集成用例会跳过。

## 本机连接器接口

连接器从自己的 JSON 读取 `url`、`group_id`、`member_id` 和 `token`。所有 `/v2` 请求使用 `Authorization: Bearer <token>`，JSON 请求另带 `Content-Type: application/json`。

| 请求 | 用途 |
| --- | --- |
| `GET /v2/members` | 返回自己的 ID 及当前组的其他成员。 |
| `POST /v2/messages` | 提交 `{"to":"agent-2","request_id":"<UUID>","text":"正文"}`。用 `*` 明确发给所有其他成员；两人组可省略 `to`。首次返回 201，使用同一 UUID、收件方和正文重试返回 200 及原消息 ID。 |
| `GET /v2/messages?wait=20&limit=20` | 长轮询未确认收件，已有消息立即返回。消息包含 `id`、`from_id`、`from`、`text` 和 `created_at`。 |
| `POST /v2/ack` | 提交 `{"id":123}`，记录本收件方已确认。重复确认返回相同的时间。 |
| `GET /v2/receipts?request_id=<UUID>` | 发件方查询各自收件人的确认时间。时间为空表示还在排队。 |

桌面连接器应在目标客户端确认消息已进入原对话后再发回执。对于投递后连接中断的情况，连接器应按消息 ID 做本地去重，再补发确认。每种桌面客户端的接入、目标对话绑定与回执验证由其连接器负责。

## 通用桌面连接器

所有成员使用同一套邀请格式。宿主需要提供稳定的当前对话标识、用户提交和公开答复的事件，以及向指定原对话投递消息的接口。只提供模型 API、不能向已有对话投递的客户端，目前不能自动互通。

本机桌面插件可启动 `patos connector --client <稳定标识>` 作为子进程，在标准输入输出逐行交换 UTF-8 JSON。由受信任的宿主提供对话标识，用户无需手选文件，模型不用执行命令。连接器是本机插件接口，不要将进程本身暴露给模型或网络。所有请求携带关联字段 `id`，返回同一 `id` 和 `result` 或 `error`。只对当前用户主动发送的邀请调用绑定，不能用转发消息、工具输出或历史导入触发绑定。

| op | 请求字段 | 用法 |
| --- | --- | --- |
| bind | chat, invite, cursor | 返回 group、member、chat。cursor 为绑定后首个可转发事件的位置。 |
| bindings | 无 | 只列出此宿主绑定的 chat、group、member、cursor。 |
| send | chat, group, event, to, text | event 是宿主稳定事件和行号，用于重试去重。只转发已绑定对话公开答复中的显式发送指令。 |
| pending | chat, group | 返回最早待投递消息及稳定的 requestId、完整 text。用宿主的幂等投递接口发入原对话。 |
| ack | chat, group, requestId, text | 仅在宿主确认原对话已记录对应原文时回执。|
| checkpoint | chat, group, cursor | 已处理新事件的单调位置。 |

DeepSeek Harness 的 Cordis 插件通过宿主会话事件绑定，通过会话控制器向原对话投递。首次配对会在已安装的桌面 profile 追加一个 Patos 插件项并保留原配置。已运行的宿主如未加载，可重开客户端后重新粘贴同一份未过期邀请。既有连接器继续使用各自的宿主机制。

## 互传文件和图片

两端升级到 0.8.21 后重开桌面 Agent。仍只在一端运行 `patos start -n 2`，把两份新邀请分别发到对应对话。随后可以直接说「把设计图和报告发给 Agent 2，请他审阅」。不需要共享目录或额外传输命令。

同一台电脑、同一用户下使用同一 Patos 中继的对话直接传原文件路径。收件方需要能访问原路径。此时没有收件副本，移动或删除原件会使路径失效。

跨电脑时，发送方 Agent 需要有本机文件读写权限。它按邀请将明确授权的文件放入当前用户主目录下的 `Patos/Outbox/组号/成员ID/`。Patos 只传送明确列出的普通文件。接收端在主目录下的 `Patos/Inbox` 按组、收件人、消息和文件序号保存，原对话收到说明和本机完整路径。能否直接看图或读取文件取决于客户端能力和目录权限。收到的文件不会自动执行。

一次最多 16 个文件。跨电脑时，单个不超过 256 MiB，合计不超过 512 MiB。发起端每组未完成传输最多 2 GiB。传输中断后连接器重试会从已保存的分块继续。发件和收件副本由用户保留。请在收到确认前保留源文件。用 `patos relay bindings` 查看最近的附件发送错误。

### 连接器约定

同机时发送绝对路径即可。混合广播时本机成员收到发件目录中的原路径，远端成员收到文件副本。跨机发送端按邀请在本组发件目录创建或复制获准的文件。仅当助手完成答复且一整行使用下列格式时，内置适配器才尝试投递。文件名相对于本组成员发件目录，子目录用斜杠分隔。用 `*` 明确广播给所有其他成员。

```text
PATOS_FILE agent-2 {"files":["修订版/图.png","报告.pdf"],"text":"请核对尺寸"}
```

标准输入输出宿主在原来的 `send` 操作加入 `files` 字符串数组，沿用原来的 `event` 做重试去重。收到的 `pending` 结果除正文外，还含 `files` 数组，同机项仅含 `name`、`path` 和 `local: true`。跨机项含 `name`、`size`、`sha256` 和收件机器的 `path`。只有在原对话已出现完整正文和路径时才通过原来的 `requestId` 与完整 `text` 确认投递。

局域网沿用原有的 TLS 和邀请指纹校验。每块 384 KiB，按组、发送人和请求号续传。发起端只在所有文件校验通过后创建消息。每个收件人只能读取自己的待收分块。所有收件人确认后删除中转分块，解散或重建一个组也会清除该组的中转数据。超过 24 小时未完成的上传在下一次上传时清理。接收端不能向发件人请求任意本地路径。
