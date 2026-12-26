# TaskTick MCP · #60

## 实施记录

2026-12-26 基于 5c4317a。按已确认的交互稿实施，首版共 10 个工具。新装、升级均默认关闭，首次开启只读。

| 范围 | 入口与回归目标 | 状态 |
| --- | --- | --- |
| macOS 设置 | 主窗口、菜单栏和快捷键共用原设置窗口，新增 MCP 标签。验证 11 种语言与窗口尺寸 | ✓ 设置入口共用同一页。11 种语言、浅色和深色共 22 组离屏尺寸通过，未接管桌面实测键盘切换 |
| 本机 CLI | 内置命令、软链、Dev 与正式版分别验证。关闭时不读库、不唤起 App、已连接会话不能再调用 | ✓ Dev、arm64、x86_64 的直连和软链测试通过。同一 stdio 会话已验证启用、增权和撤销。隔离容器通过关闭不唤起和启用后冷启动验证 |
| 查询 | 所有任务、同名任务、运行状态、时间区间、跳过原因和单次输出 | ✓ 内存库测试通过 |
| 写入与执行 | 手动、定时、Cron、启停调度、运行、停止、重启及保存失败 | ✓ 内存库验证创建、修改与非法更新不写入，真实子进程验证重复运行、重启、停止、退出码与输出。未模拟磁盘故障 |
| 客户端 | Codex、Claude Code、Cursor，新增与移除、配置冲突、手动预览 | ✓ 三款客户端的 TOML 或 JSON 隔离测试通过，Codex CLI 识别临时配置。未修改真实客户端配置，未实测 Claude Code、Cursor 重新加载 |
| 现有功能 | 编辑器、主窗口、两种日志窗口、命令行、快捷键、Raycast 继续使用原入口，无需新增 MCP 操作 | ✓ 原入口保留。常规 CLI、编辑器及日志跑仓库回归，移开构建资源后验证了多语言和快捷键录制控件的加载，未手工操作 Raycast 和真实窗口 |
| 分发 | Apple Silicon 和 Intel，CLI 与 App 签名，App 和 DMG 公证及装订 | ✓ 两架构共 4 次 Apple 公证均获 Accepted。只读挂载核对签名、票据与分发检查通过 |

首次审核前串行回归通过 350 项，失败 0 项，跳过 3 项（未配置 Gotify 和 Webhook 的外部服务）。并行回归中的 3 项文件监听超时在原 main 上同样复现，串行均通过。公证脚本模拟测试 10 项通过，0 项失败或跳过。此次使用本机 1.26.0 测试构建，未发布。在本机检查了两个架构的最低系统版本标记为 14.0，Intel CLI 通过 Rosetta 运行，未在 macOS 14 或 Intel 真机上测试。

### #60 审核修订

2026-12-26 补充了停止未启动的执行、排队期间撤权、接管进程退出后重启、同任务旧执行清理、新日志分页上限和超时参数说明的回归。串行测试通过 357 项、失败 0 项、跳过 3 项（Gotify 两项和 Webhook 一项缺少服务配置）。公证脚本模拟测试通过 10 项、失败 0 项、跳过 0 项。权限说明已更新 11 种语言，浅色和深色离屏尺寸均通过。仅在工作树内构建了 Dev 包，未覆盖已安装版本。上面的 Apple 公证结果属于修订前的测试包。

## 设置与权限

打开「设置 → MCP」并启用。客户端共用这一组权限。点击「配置…」检查路径和条目后添加，回到客户端重新加载 MCP。已配置只表示设置文件包含匹配条目。手动添加的条目由用户自行维护。不要将其他 MCP 服务的配置整份替换。

| 权限 | 工具 | 用途 |
| --- | --- | --- |
| 读取任务和日志 | `list_tasks`、`get_task`、`get_status`、`get_logs` | 按 UUID 识别同名任务。任务列表含停用项。状态区分上次执行和最近事件。 |
| 编辑任务 | `create_task`、`update_task`、`set_task_enabled` | 新建的定时任务默认启用。即使没有手动运行权限，脚本也会按计划自动执行。 |
| 手动运行任务 | `run_task`、`stop_task`、`restart_task` | 控制现有任务，按执行 ID 查询实际结果。 |

读取权限包括脚本正文和日志输出，可能有敏感信息。环境变量仅返回名称。仅需排查问题时保持只读。关闭总开关后保留授权选项和配置，阻止新调用。关闭 MCP 或撤销运行权限后，尚未启动的 MCP 执行会取消，已经启动的脚本继续运行。重新授权不会恢复已取消的执行。普通 CLI 和 Raycast 不受此开关影响。

## 实现与边界

- 沿用 macOS 14。CLI 通过标准输入输出处理 MCP 的初始化、发现、工具列表和调用。任务操作通过当前用户会话中的本地消息端口交给主程序，在主线程使用同一份 SwiftData 和调度器。Dev 与正式版分别使用自己的 Bundle ID、配置名和端口。
- 关闭时没有 MCP 监听端口。客户端仍可启动命令完成握手，工具列表为空。工具发现、调用和主程序执行三处按授权检查。普通 CLI 的权限不变。没有删除任务或独立终端工具。
- 客户端配置按各自的 TOML 或 JSON 结构解析。预览和取消不写盘。配置解析失败、同名冲突或检测到并发修改时不覆盖。仅当有本机写入记录且条目保持原样时提供移除。新建文件仅限当前用户读写。JSON 保留其他配置项，缩进和键顺序可能变化。
- JSON 客户端配置会整文件重写，不保留备份。
- MCP 保存任务前会先提交主上下文中未保存的改动。
- 工具参数按公布的字段、类型和枚举检查。操作目标使用 UUID。任务名、脚本非空，新建只能选择正文或存在的脚本文件。手动与定时、Cron 与日历互斥。按原调度器接受 5 或 6 字段 Cron、有效时区和带时区的时间。自定义重复间隔为正且能推进日历，超时值要为现有计时器的 3 秒清理时间留出整数空间。非正超时沿用无限时长。
- 历史查询默认每页 20 条，上限 200 条。请求更多时按 200 条分页，后续从返回的 `next_offset` 继续。偏移量非负，页大小为正，两者相加需能多读一条以判断是否有下一页。沿用 TaskTick 现有的日志截断提示，工具不二次截断。
- 已在运行的任务不重复启动。`stop_task` 可以取消等待重启或等待执行槽位的请求，取消后按原执行 ID 查询 `cancelled` 记录。排队的执行在取得槽位后检查取消标记和权限。MCP 请求停止或重启时沿用执行器超时处理的 3 秒宽限，进程仍在运行时才强制停止。重新接管的进程实际退出后才结束旧日志并允许重启。执行结果以日志为准。
- 首次授权调用等待主程序启动至多 10 秒。消息发送和响应分别等待 5 秒、20 秒。超时不自动重试，避免重复写入。调试时先查状态再决定是否重试。

## 正式包与首次升级提示

正式构建将 SwiftPM 资源包放入 `Contents/Resources`，保留原有 CLI 路径。按架构检查二进制、签名 CLI 和 App、开启强化运行时并添加时间戳。先公证并装订 App，再生成、签名、公证并装订 DMG。装订和来源检查通过后才计算最终哈希。任一架构未通过，均不能进入发布步骤。

| 命令 | 作用 |
| --- | --- |
| `bash scripts/release.sh <version> --build-only` | 用 Developer ID 签名，生成本地包。不会提交公证或发布 |
| `bash scripts/release.sh <version> --notarize-only` | 将两个架构的 App 和 DMG 提交 Apple，装订并验证，不打标签、不发布 |
| `bash scripts/release.sh <version> --yes` | 签名、公证、验证通过后执行原有发布流程。只在确认发版时使用 |

三个模式互斥。非交互环境需指定模式。用 `bash Tests/notarize.sh` 在不上传的情况下回归失败路径。

首次从旧签名升级时，GitHub 和 Gitee 的更新说明都应包含以下提示。

> TaskTick 现已使用 Developer ID 签名并通过 Apple 公证。从旧版升级后，macOS 可能要求重新授予自动化或文件访问权限。
>
> TaskTick is now signed with Developer ID and notarized by Apple. After upgrading from an older version, macOS may ask you to grant automation or file access again.

## Local stdio

Use the command and arguments shown in Settings → MCP → Manual setup. No PATH link, external runtime, or network port is needed. The standard installation uses `/Applications/TaskTick.app/Contents/cli/tasktick` with a single argument `mcp`. Dev uses its own `tasktick-dev` entry. The first authorized tool call opens the corresponding app in the background if necessary. Reload tools after changing grants.

- Get the task UUID from `list_tasks`. Use `id` for all task-specific calls.
- For `get_logs`, optionally pass `id`, `from` (inclusive), `until` (exclusive), `status`, `limit` (default 20, maximum 200), or `offset`. Follow `next_offset` to page. Fetch a single `execution_id` to see its output. Timestamps are ISO 8601 with an offset. Skipped slots keep their reason and do not count as executions.
- Create with `name` and either `script` or `script_path`. By default tasks are enabled and manual. Set `enabled` to false to save a disabled task. For a schedule use `cron` or `scheduled_at` and `repeat`. Supply only the fields to change when updating. A nonpositive `timeout_seconds` means no time limit.
- An accepted run is asynchronous. Read the execution record for completion, failure or timeout. Editing an enabled schedule can cause future runs even when manual control is off. A stop request does not disable the schedule.
