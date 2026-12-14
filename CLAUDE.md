# AgentStatusBoard — 项目须知（给 Claude Code / Codex 会话）

macOS 菜单栏水球 + 桌面悬浮窗，实时显示 Codex / Claude Code (CC) / Grok Build / Antigravity 的会话状态（进行中 /
需处理 / 已完成）和 5h/周用量**余额**。原生 Swift（SwiftUI + AppKit），Swift Package
Manager，LSUIElement（无 Dock 图标）。以**源码**分发，各自本机编译 + 通过 GitHub 自更新。

当前发布版本：**v1.39**（每版"为什么"见 `CHANGELOG.md`）。

> **维护须知**：这份文件是本项目的"活文档"，会话进入此文件夹会自动加载它。凡是改动了
> 编译 / 发版流程、关键约定或踩坑经验（包括上面的版本号），都要顺手同步更新这份 `CLAUDE.md`，
> 别让它跟代码漂移。

## 编译 / 运行 / 测试
- `swift build` / `swift test` —— 编译 + 单测（Swift Testing 框架）。
- `./script/build_and_run.sh run` —— debug 编译、安装到 `~/Applications` 后启动稳定副本。
- `./script/build_and_run.sh package` —— release 编译 → 隐藏 `.build/packaging/AgentStatusBoard.app`，zip 仍在 `dist/`。
  组装完 bundle 后会 **ad-hoc 签名**（`codesign --force --deep --sign -`），见坑 7。
- `./script/agent-hooks/autostart.sh on` —— 装到 `~/Applications` + 写 LaunchAgent + kickstart，
  然后 **pgrep 轮询确认真的起来了**，没起来就自动 bootout + 重新 bootstrap，最后 `open` 兜底。
  **这是让新构建"生效"的方式**（App 由 launchd 托管、`KeepAlive=false`）。
- **改完代码让本机生效的固定套路**：`build_and_run.sh package` → `autostart.sh on`。

## 架构（事件驱动，非轮询）
Hook 脚本写状态、Swift App 读状态。
- **Hook 脚本 `script/agent-hooks/`**：CC hooks（配在 `~/.claude/settings.json`）、Codex hooks
  （配在 `~/.codex/config.toml`）调用 `record.sh` / `cc-hook.sh` / `codex-hook.sh` /
  `codex-notify.sh`，写 `~/.agent-status-board/sessions/<source>-<id>.json` + 追加
  `activity.jsonl`；`classify.py`（Stop 时后台跑）用 LLM 判"是否需要你输入"+一句话摘要。
- **`Sources/AgentStatusBoard/Services/SessionEventCollector.swift`** —— 核心。读状态文件 +
  实时 transcript，决定每个会话的状态 / 标题 / 过滤。另有 `grokDesktopTasks`：Grok Build
  桌面端不触发 hook，只读 `~/.grok/agent-host-daemon/` 的 meta.json + 子代理目录 + `daemon.log`
  （日志解析在 `Services/GrokDaemonLog.swift`，见坑 11）。
  Antigravity 桌面端也直接读本地文件，由 `Services/AntigravitySessions.swift` 读取 SQLite 副本和会话注释（见坑 12）。
- `Services/SessionNames.swift` —— 显示名覆盖，读 `~/.agent-status-board/names.json`。
- `Services/UsageCollector.swift` —— Codex 用量（实时 `chatgpt.com/backend-api/wham/usage`）
  + CC 用量（Anthropic 限流响应头）+ Grok 周额度（`grokUsage`，只读本地文件、不起进程，见坑 11）。
- `Services/AntigravityUsage.swift` —— 调用 `agy usage` 获取 Gemini 和 Claude/GPT 的 5 小时与周余量（见坑 12）。
- `Stores/BoardStore.swift` —— `@Published` 状态、刷新循环、用量抓取节奏、各工具显示与否（见坑 15）。
- `App/StatusItemController.swift` —— 菜单栏液态玻璃水球（Core Graphics 自绘）。每个已装工具一颗（账号失效的不算，见坑 15），
  靠固定顺序 Codex → CC → Grok → Antigravity 区分。Codex/CC 球是 5h 余量，Grok 球是周余量，
  Antigravity 球是 Gemini 5h 余量，缺 5h 数据时用 Gemini 周余量。
- `Views/DesktopWidgetView.swift` —— 桌面悬浮窗。「最近完成」（v1.39）和余量区的 Antigravity 组（v1.38）**默认折叠**，
  点标题行展开。这是用户要的：会话一多，列表会把余量区挤出屏幕。状态是视图 `@State`，不持久化，重启回到折叠。别改成默认展开。
- `Views/StatusViews.swift` —— 状态视觉件（玻璃 LED 等）。

## 关键约定 & 坑（改这些地方前必看）
1. **Hook 跑的是 `~/.agent-status-board/bin/` 里的副本，不是 repo 里的**。改完任何
   `script/agent-hooks/*` 运行时脚本，必须重跑 `install.sh`（或走自更新）推到 bin，否则不生效。
2. **会话名解析顺序**（SessionEventCollector）：`names.json` 会话-ID 置顶 → `names.json` 路径
   置顶 → CC 自带 custom/ai 标题（从 transcript 读）→ 文件夹名。**CC 对没手动改过名的会话不存
   任何短标题**（只有冗长 ai-title + 文件夹名）——短的人类名只能来自 `names.json`。别再靠"换
   一个自动来源"去修错误标题。
3. **"正在执行"以 transcript 为准、不信 hook 记录**。goal / 自动模式自主连跑会停止触发 CC hook、
   事件记录会冻结。`refinedStatus()` 用 transcript 信号：助手回合答完静置 >60s → 完成；tool_use
   挂起 >90s → 需处理（红）。保留 / 老化按 transcript 真实活动时间算，不按（可能冻结的）hook 时间。
4. **定时 / 自动化 Codex 会话会被隐藏**（`codexIsHidden`）：它们 rollout 的 `session_meta`
   带 `thread_source: "automation"`（交互会话是 `"user"`）。**这是用户特意要的**（不想在看板上
   看到每日 sync/backup 定时任务）——别"修回来"。**CC 侧同理**：launchd 定时任务用 `claude -p`
   起的无头会话，继承 launchd 的工作目录 `/`（交互会话永远在某个项目目录里），记录 cwd 为
   `"/"` 的会被 `ccIsHidden` 隐藏——同样是用户特意要的，别"修回来"。cwd 规则**故意只认 `/` 这一条**，
   其它路径（含空 cwd）一律 fail-open 照常显示，绝不误隐真实会话。
   **脚本起的 `claude -p`（v1.37，用户要的）**：横评脚本在 `$TMPDIR/ws.XXXXXX` 临时目录里起 Claude 答题 / 判分，
   一晚几十个，会话名只有 `ws.xxxxxx`。`ccHeadIsHeadless` 读 transcript **开头**（追加写、开头不变，按 stat 戳缓存，
   只查本来要显示的行，最多读 1 MB）判"程序起的"，三条信号任一即隐藏：`derived-from` 里父会话 `via: "subprocess"`
   （在别的 CC 会话的 shell 里跑的 claude，首条提示写入前就有）；首条 `user` 记录 `entrypoint == "sdk-cli"`
   （终端 / launchd 的 `claude -p`）；首条 `user` 记录 `turnOrigin == "sdk"` **且** `entrypointInherited == true`。
   **单看 `turnOrigin == "sdk"` 会误隐真会话**：桌面端从一个会话另开的会话（关联会话、worktree 会话，首条是
   "Background (from the session that started this one)" 或 "Linked sessions now"）首条也是 `sdk`，但 entrypoint
   是自己的 `claude-desktop`、不是继承的——真机记录上实测出 12 个，别放宽回去。首条提示还没写完（没有换行）→ 未定、
   不缓存、照常显示，下一轮再看。
5. **用量·Codex**：优先实时 `wham/usage`；抓取偶发失败时**保留上次实时值、不要退回本地 rollout
   快照**（快照数字不一样、偏低）。`wham/usage` ≠ rollout 的 `token_count`，是两个不同指标。
6. 菜单栏水球显示 5h **余量**（100 − used），随消耗 green→amber→red。
   **CC 授权与错误**：桌面端已登录不代表看板的 `cc-token.json` 已换成新账号。
   `UsageCollector.claudeUsage()` 返回明确的成功/失败结果；401/403 清除旧账号的用量并显示
   重新授权提示，网络错误保留上次有效快照。token 文件更新会在下一次 3 秒刷新时触发新查询，
   并丢弃旧 token 的在途响应。点击刷新也会强制查询用量。禁止把失败伪装成 0% 或一直获取中。
   授权脚本必须等 CLI 真正成功、捕获完整 token 后才原子替换文件，失败保留旧文件；
   OAuth 回调等待须保持进程存活，不能停止脚本后继续使用旧链接。所有诊断必须遮盖凭证。
   **桌面窗口**：标题区域提供独立的 AppKit 拖动入口；按钮和会话行保留点击行为。
   `NSWindow.performDrag` 立即返回，并不代表拖动完成；只能在鼠标真正释放后保存/校边界，
   否则会在 WindowServer 接管时重新定位窗口、打断拖动。关闭/移除拖动区必须清理监视器。
   位置按屏幕可用区域校正，内容尺寸变化不应污染顶部锚点。App 启动时检查相同 bundle ID
   的旧实例，并持有 OS 文件锁，避免并发启动竞态；重复启动唤回旧窗口。
   App 已运行时也会结束随后打开的同 bundle ID 旧版副本。只有 `~/Applications` 是稳定运行入口；
   构建副本藏在 `.build/packaging`，安装成功后仅清理经身份校验的旧 `dist/AgentStatusBoard.app`。
7. **原地升级必须签名**（自更新命脉）。Swift 链接器只给 binary 一个 linker-signed 签名，
   Info.plist 没绑、resources 没封印。**全新安装能跑，但同一路径整包替换后下一次启动会被
   macOS 打死**：`SIGKILL (Code Signature Invalid)` / CODESIGNING `Launch Constraint Violation`，
   接着 launchd 卡在 `job state = spawn failed`、`last exit code = 78 (EX_CONFIG)`——而
   `launchctl kickstart` 仍然返回 0，看起来"成功了"。所以：
   (a) `build_and_run.sh` 组装完 bundle **最后一步**做 ad-hoc 签名（之后不准再改动 bundle）；
   (b) **绝不给"已安装 + 已注册"的副本补签**——补签会让它和 launchd/BTM 注册对不上，
   变成每次 spawn 都 EX_CONFIG（踩过，只能 bootout 重注册才能救回来）；
   (c) `autostart.sh` 起完必须 pgrep 确认，没起来就 bootout + 重新 bootstrap。
   **bootout 会杀光该 job 里的所有进程**。新版更新器用独立 launchd job 执行，允许重注册 App job。
   为兼容旧版 `nohup` 更新上下文，安装脚本仍保留 `XPC_SERVICE_NAME != $LABEL` 守卫，避免杀掉自己。
8. **改 `~/.codex/config.toml` 必须按 TOML 结构读、只追加缺失项**（`script/agent-hooks/codex_toml.py`）。
   Codex 保存时会把字符串改成双引号、丢掉注释（包括我们的 `# >>> agent-status-board hooks >>>` 标记）；
   Computer Use 会把 `notify` 改成多行数组，用 `--previous-notify '["\/…\/codex-notify.sh"]'` 串上我们。
   逐行正则认不出这些，曾插出第二个 `notify`、复制整段表 → `duplicate key`，Codex 起不来（2026-10-15）。
   所以：已接入（与引号/标记无关；notify 值里任何位置有 `codex-notify.sh` 就算，**绝不替换**，否则
   codex-notify.sh ↔ Computer Use 死循环）就一字不改；缺什么只追加什么，不删不搬（`[hooks.state]`
   信任按位置记）；配置已不合法就不碰。改安装 / 卸载脚本后跑 `python3 script/tests/test_codex_config.py`。
9. **自更新绝不覆盖 git 检出的源码**（`script/update.sh`）。App 拿远端 `VERSION` 比的是**正在运行的
   bundle 版本**，不看检出目录，所以发版、或装回旧的 `dist/` 构建，都会让本机 App 自更新；开发机上
   `update.json` 的 `checkout` 就是本 repo。旧版末尾 `rsync -a --delete` 把下载的 main 整个盖上来：
   2026-10-15 发 v1.32 后，未提交改动、未跟踪和被忽略的文件（新测试、`PROJECT_MEMORY.md`）全被抹掉。
   现在检出是 git 工作树（或含 `.git`）就跳过源码刷新（源码用 git 自己更新），照常重装 App、刷新 bin
   副本；zip 安装照旧整目录刷新。改 `update.sh` 后跑 `python3 script/tests/test_self_update.py`。
10. **更新状态和唯一入口**：更新点击状态由 BoardStore 共享，不能放在视图的永久 `updating=true`。
    `UpdateChecker` 把 updater 复制到 `~/.agent-status-board/updates/<UUID>/`，通过独立 job bootstrap，
    updater 优先取 App 自带的 `Resources/update.sh`，避免 git 源码保留旧脚本影响后续更新；
    读私有 `status.json` / `update.log`；下载、编译、安装、失败均有状态，失败可重试。下载有时限，
    updater 用互斥锁防并发，安装失败保留并恢复旧 App；成功必须核对稳定二进制完整进程路径。
    调试/日志/验证也经稳定安装入口，不再 `open -n dist/...`。修改构建/安装后运行
    `python3 script/tests/test_app_install.py`；Swift 的 launchd smoke 用本地无害 fixture：
    `ASB_LAUNCHD_SMOKE_TEST=1 swift test --filter updateJobActuallyRunsOutsideTheApplicationJob`。
11. **Grok Build：桌面端读文件、不走 hook；命令行 Grok 的 hook 一律跳过**（单测 `GrokTests.swift`）。
    - 桌面端会话不触发 hook，`grokDesktopTasks` 只读 `~/.grok/agent-host-daemon/`（根目录可注入 `grokDaemonDir`）：
      `sessions/<id>/meta.json` 一个会话一行（`isArchived` 跳过、坏文件跳过不抛错）。标题：names.json 会话-ID 置顶 →
      meta.title → 文件夹名（不认路径置顶，Grok 自带真实短标题）。点击行只激活 Grok Build（无深链）。
    - **子代理隐藏**（与 v1.26 隐藏 CC 子 agent 同一裁决）：`projects/*/agent-transcripts/<父>/subagents/<子>.jsonl`
      建子→父映射；子会话不单独成行，它的轮次并进顶层父会话那一行判状态。目录读不到 → 什么都不隐藏（fail-open）。
    - **状态看 `daemon.log`**（`GrokDaemonLog.swift`；只解析尾部 1 MB，按大小+mtime 缓存，没变不重解析）。逐字子串：
      轮次开始 `turn-routing: Selected Agent Host turn runtime {…"conversationId","generationUUID"…}`；轮次结束
      `Turn terminal blob reads {…"sessionId","turnId"…}`；步骤 `RunInference invocation=<轮次UUID>-<n>-<后缀>`；工具
      `nal.tool_call.start / success / failure meta={… harnessToolName: "…", toolCallId: "…"}`（JS 风格，id 里有字面
      `\n`，按引号间原文比）；Shell 闸 `Shell stream: approval gate reached / allowed command {…"toolCallId":…}`；
      分类器 `smart_mode.classifier_call meta={… toolId: "…", decision: "allow"}`（不是 `.started` / `_rpc`）。
      无时间戳的行沿用上一条带时间戳行的时间；工具调用归到它之前最近一条步骤行的轮次。日志跨 daemon 重启累积：
      `agent-host-daemon entered at <n>ms` = daemon 进程启动，此前未结束的轮次（结束时间取沿用的时间戳，没有就不给）
      和调用一律视为结束、步骤指针清空；开始超 12 小时仍未结束的轮次照旧当残留忽略（第二道保险）。判定（顶层会话连同子代理）：
      有待批准 → **红「等待批准」**；否则有打开的轮次（有开始无结束）→ 正在执行；否则
      完成，时间 = max(`updatedAtMs`, 最近一次轮次结束)。待批准只看打开轮次里未结束的调用：Shell 到闸未放行 ≥3 秒
      （放行了还没完 = 长命令在跑）；`Task` 永不算（子代理在干活）；其它工具 ≥30 秒未结束且没有分类器 allow（搜索 /
      抓网页的批准框不写日志，只能靠超时）。日志里没有该会话的轮次、或日志不存在 / 读不了 → 退回 `updatedAtMs`
      距今 <60s 正在执行、否则完成。**绝不用 `session.sqlite` / `-wal` 的修改时间**：App 启动、数据库整理会碰，
      所有会话会假装"正在执行"、时间列变"刚刚"。
    - **Grok 行没有「忽略，标为完成」右键菜单**（`DesktopWidgetView.offersDismiss`）：Grok 的红是日志里的事实、不是
      LLM 猜的，且 evidence 是 Grok 自己的 meta.json，绝不能写。`SessionDismiss` 另有一道闸：只改
      `~/.agent-status-board/sessions/` 里的记录，别处路径一律返回 false。
    - 命令行 / 无头 `grok` 继承 `~/.claude/settings.json` 的 hooks，会调到 `cc-hook.sh`（以前被误记成
      `claudeCode-<id>`）。`cc-hook.sh` 开头见 `GROK_HOOK_EVENT` 非空：先读空 stdin（不读会让调用方大
      payload 时 SIGPIPE）再 `exit 0`，不写记录、不跑 classify。别去改 `~/.grok/` 的配置来"修"它。
    - 额度纯读文件、**绝不起 grok 进程**，`~/.grok/auth.json` 存在才读，每 60 秒一次。两个来源：
      ① Grok Bot 缓存 `~/Library/Application Support/Grok Bot/sand-client-persistence/`，文件名是键名的
      小写无填充 base32（可带 `.blob`），取解码后以 `.weekly-usage.cache` 结尾的：`value.reading.usage.
      percentUsed`（精确 0–100）、`nextResetMs`、`unifiedPlanName`，读数时间 `value.reading.readAtMs`；
      ② `~/.grok/logs/unified.jsonl` 从尾部倒读最后一条 `billing: fetched credits config`：`ts`、
      `ctx.config.creditUsagePercent`（向上取整的整数，**用量为 0 时字段缺失 = 已用 0%，不是解析失败**）、
      `ctx.config.currentPeriod.end`、`ctx.subscriptionTier`。两边都有取读数时间更新的（同刻取 Grok Bot）；
      **例外**：日志更新、同一周期（重置时间差 <1 小时）且 `ceil(Bot 已用) == 日志已用`（日志缺字段=0 时要求
      Bot 也是 0）→ 日志只是把 Bot 的数向上取整，仍用 **Bot 的精确值**，读数时间取日志的。套餐名固定：日志的
      `subscriptionTier`（完整名）优先，没有才用 Bot 的 `unifiedPlanName`，不随已用值的来源切换。
      重置时间已过 = 新周期（已用 0、重置时间空）。读数超 2 小时，余量区标"N 小时前快照"并变暗。
12. **Antigravity：桌面端读文件、不装 hook**（单测 `AntigravityTests.swift`）。
    - 已装判定为 `~/.gemini/antigravity/` 或 `/Applications/Antigravity.app` 存在。会话只读可注入的桌面根目录。
      `~/.gemini/antigravity-cli/` 和 `~/.gemini/antigravity-ide/` 属于不同入口，读它们会把后台派发的任务带上看板。
      点击行激活 `com.google.antigravity`，无会话深链。行内无「忽略，标为完成」菜单。
    - `conversation_summaries.db` 的 `conversation_summaries` 提供会话 ID、标题、状态、`not_fully_idle`、
      `parent_conversation_id`、`nesting_depth`、`last_modified_time`、`last_user_input_time` 和 `workspace_uris`。
      实测每轮开始写 `RUNNING` 和 `not_fully_idle=1`，结束写 `IDLE`，中间不更新。子代理沿父 ID 并入顶层；
      缺父记录的子树以最上层可见会话为根，父链成环则保留各行。
      完成的行和其它来源一样走「最近完成」的自适应规则（不常驻、不单独滚动列表）。
    - `daemon/hub_*.json` 只解码正整数 `pid`。任一进程通过 `kill(pid, 0)` 检查（包括 `EPERM`）才判运行；
      否则所有会话完成。运行信号为 `RUNNING` / `BUSY` / `CANCELING` 或 `not_fully_idle=1`。
      空状态、`UNSPECIFIED` 或未知状态退回 `last_modified_time` 距今不足 60 秒的判定。
      候选运行会话的 `conversations/<id>.db` 或 `-wal` 须在 6 小时内有修改，两者均不存在时跳过此检查。
    - 只查询在跑会话的 `steps`。步骤状态会在运行期间实时写入（实测 8 为 GENERATING，3 为 DONE）。
      家族中任一运行会话出现 9（WAITING）即标红「等待批准」，否则有运行会话则为正在执行，其余为完成。
      **步骤 9 表示等待用户批准是推断，发版后待桌面端实测。**
    - 运行和红行的时间取家族内库及 WAL 修改时间、`last_modified_time`、`last_user_input_time` 的最大值。
      完成取家族内 `last_modified_time` 最大值，无有效值时取库及 WAL 的修改时间。忽略 `0001-01-01` 零值。
      标题顺序为 names.json 会话 ID 置顶 → `annotations/<id>.pbtxt` 的 `title`（UTF-8，处理引号和反斜杠转义）
      → summary 标题 → `workspace_uris` JSON 数组首个 `file:///` URI 的文件夹名 → Antigravity。
    - SQLite 用 WAL 模式。原库缺 `-shm` 时只读打开也可能失败，不在原库路径打开 SQLite 或持锁。
      把 `.db` 和现有的 `-wal` 拷到看板的私有临时目录，以**读写**方式打开副本查询（只跑 SELECT），查完清理。
      **别改回只读打开**：库在静止时是 WAL 模式且没有 `-wal` / `-shm`，系统 SQLite 只读打开这种文件会
      `SQLITE_CANTOPEN`——v1.36 初稿就因此在真机数据上一行都读不出来，单测夹具（非 WAL 库）没测到。缓存按两个源文件的大小和 mtime；
      拷贝期间检测到变化、拷贝失败或查询报错均沿用上次成功结果。
    - 额度只运行可执行的 `~/.local/bin/agy usage`。首次启动查询、之后每 5 分钟一次；手动刷新距上次至少 60 秒。
      后台最多一个命令在跑，cwd 是家目录，设置 `AGY_CLI_DISABLE_AUTO_UPDATE=1`，stdin / stderr 接空设备，
      30 秒超时终止。只解析已知的四列 TSV 行（模型、周期、剩余百分比、可空重置时间），原始输出不入日志。
      Gemini 与 Claude/GPT 分别显示 5 小时和周余量。失败沿用上次成功读数，超 2 小时标快照并变暗。
    - 组件余量区的 Antigravity 组**默认折叠**（v1.38，用户要的：它行数是别家的两三倍，太占地方）。
      标题行右侧是最紧窗口的「剩N%」和箭头，点标题行切换。状态是视图 `@State`，不持久化，重启回到折叠。
13. **3 秒刷新只重读变了的文件**（`Services/FileStampCache.swift`，单测 `RefreshCacheTests.swift`）。
    `sessions/` 里攒了 2,400+ 条记录（hook 只写不删，**别去删用户的记录文件**）。v1.36 每次刷新全部重读重解码，
    每个日期新建两个 `ISO8601DateFormatter`（ICU 很贵），刷新一次耗约 1 秒 CPU、每 3 秒冲到 50–99%。现在：
    记录解码结果、CC transcript 的 `ccDetail`、Codex rollout 的 `codexIsHidden`、`activity.jsonl` 尾部，
    都按 stat 戳（设备 + inode + 大小 + mtime/ctime 纳秒）缓存，戳不变就不读。**先 stat 再读**，写入撞上读取
    最多下一轮多读一次，不会留下旧值（rename 也会改 ctime）。路径是符号链接时，链接自身的 inode 和 ctime 也算进
    戳里，读取中途换掉链接再换回同一目标也能发现。stat 失败（例如 `deny readattr` 的 ACL：读得到、stat 不了）
    就不缓存、每轮照旧直接读。读失败不缓存（下一轮重试），解码失败缓存到文件变。这一轮没再见到的路径会被清掉
    （删掉的文件随之消失）。依赖 `now`、names.json、存活会话列表的判断仍然每轮重算，看板显示不变。
    前提是写入方走 write / rename（record.sh、classify.py、SessionDismiss 都是）；经共享内存映射写、没 msync
    的话时间戳不变，缓存看不到。CC / Codex 的根目录可注入（`claudeProjectsDir`、`codexSessionsDir`），供单测用。
    日期一律走 `ISO8601Parsing.date(from:)`（两个格式器只建一次，加锁共用），别再按值新建格式器。
    **没有按 `updatedAt` 提前丢弃旧记录**：CC 的 running 记录可以被 transcript 的新活动"救活"，单看记录时间会误隐。
14. **动画别每帧重画**（只省 CPU，画面不变）。菜单栏水球：15 fps 定时器，每帧都重新排版数字、画渐变，
    常驻约 6–9% CPU。水波是周期运动（相位 = t × 2.3），15 fps 下一个状态只有约 41 帧不同的画面：
    `StatusItemController.redraw()` 把相位取整到这 41 档，每档用 `renderImage` 画一次后缓存，
    球的内容（计数、余量、颜色）、菜单栏高度、屏幕倍率变了才清缓存，降到约 1%。门面红球的呼吸：
    `TimelineView(.animation)` 默认跟屏幕刷新率（ProMotion 120 Hz），限到 30 fps。注意每一帧都会让
    SwiftUI 重新布局整个窗口（`NSHostingView.layout` → 整棵视图图），只有红球在动也一样，所以红色期间
    仍有约 12% CPU。
15. **「已装」≠「显示」**（v1.38，`Services/UsagePresence.swift`，单测 `UsagePresenceTests.swift`）。
    `*Available`（auth 文件在不在）只决定**要不要去查余量**；余量区和菜单栏水球看 `*Shown`。
    同事账号被封后 App 没卸载，auth 文件还在，原来会一直显示旧读数或「重新授权」提示。
    某工具**同时**满足两条就不显示：
    ① 最近一次读数距今超过 3 天再加 1 小时。多出的 1 小时用来吸收写盘节流的误差，否则关机近 3 天再开会误藏；
    ② `snapshot.tasks` 里它最近 3 天没有会话。
    读数时间取读数自身的时间：Codex 本地 rollout 兜底快照按快照时间，Grok / Antigravity 按 `readAt`。
    其中 Codex 快照没有合法时间戳的行直接跳过，**绝不拿当前时间顶替**，否则被封账号每次重启都会续命。
    读数时间截到不晚于当前时间，文件里存着的未来时间按当前时间算，也可以被新读数覆盖。
    从没读数就从 `firstSeen` 起算，即本功能第一次看到它已装的时间。
    这两个时间持久化在 `~/.agent-status-board/usage-seen.json`：`lastReading` 只增不减，写盘节流 1 小时，原子写；
    文件坏了当空记录。**隐藏期间照样查余量**，否则重新登录后回不来。
    第 ② 条是为了不藏正在用的工具，例如没配 cc-token 的 CC，水球上还挂着进行中任务数。别删掉第 ② 条。

## 发版 / 分发
- `VERSION` 文件是**版本单一来源**。App 每小时比对远端 `raw.githubusercontent.com/.../VERSION`
  与本地，远端更高才更新。
- **`./script/release.sh <版本>`** = bump VERSION + commit（`git add -A`）+ 注解 tag + push main
  + push tag + `gh release create`（说明取 CHANGELOG 里对应的 `## v<版本>` 段落——**先写好该段**）。
- **铁律：合并了任何带功能改动的 PR（哪怕只改 hook 脚本）后，必须 bump VERSION 再发版**，否则
  自更新分发不出去、`main` 会领先 tag。
- `main` 受分支保护（PR + 1 审批）。owner（walle0624）可 `gh pr review <N> --approve` 后
  `gh pr merge <N> --squash`。`release.sh` 直推 main（显示 "Bypassed rule violations" 属正常）。
- 审 PR：`./script/review-pr.sh <N>` 拉进隔离 git worktree、编译 + 测试、列 diff。
- 网络：github.com 直推通过本机 FlClash 代理正常工作；别预设"被墙"就绕 API。

## 安全（不可违反）
- 密钥 / token 只放 `~/.agent-status-board/`（chmod 600），**绝不提交进 repo**。repo 是公开的
  （这样别人下 `VERSION` 免 token）。
- 不硬编码 Claude / Anthropic API key；"需要输入"分类器走任意 OpenAI 兼容端点，配在
  `~/.agent-status-board/classify.json`。
- 绝不打印 token。

## 更多细节
- `AI-SETUP.md` —— 安装 / 配置指南（写给 AI 在新机器上执行）。
- `CHANGELOG.md` —— 每版历史（每个修复的"为什么"）。
- `README.md` —— 概览。
