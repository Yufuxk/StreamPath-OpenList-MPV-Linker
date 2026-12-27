# CLI 命令参考

示例使用 `spc`，也可替换为 `stream-path`。尖括号里的名称需要替换为实际值。终端帮助 `spc <命令组> <子命令> --help` 与 `spc schema <命令组> <子命令> --json` 列出当前二进制的参数和枚举。

## 公共选项

| 选项 | 用法 |
| --- | --- |
| `--data-dir <绝对目录>` | 指定数据根。有多份数据时必须明确选择。 |
| `--output text\|table\|json`、`--json` | 默认 `text`。集合使用表格，单项默认按字段展示。JSON 保留完整数据，写入 stdout。 |
| `--request-id <UUID>` | 指定请求 ID，用于查回执或原样重试。 |
| `--timeout <秒>` | 默认 30 秒，允许 1–3600。网络列表和任务可能包含多次独立请求。 |
| `--no-color`、`--non-interactive` | 禁用颜色和交互。非交互录入凭据使用受控 stdin。 |
| `--help`、`--version` | 查看帮助和 CLI 版本。 |
| `--limit <1–200>`、`--cursor <游标>` | 仅用于标有「分页」的命令，默认每页 50 条。沿用原筛选条件，库发生变化后从第一页重新查。 |

下表中的「在线」写入需要配套桥接 DLL，由持有数据根的 GUI 提交，也可在 GUI 退出后独立执行。「独占」写入应先退出使用该数据根的 GUI。命令默认只读取本机数据，联网命令在表内标明。

## 环境、设置与来源

| 命令 | 操作与结果 |
| --- | --- |
| `doctor` | 读取或诊断数据目录，显示配置与库版本、协调状态和恢复状态。 |
| `app status` | 读取所选数据根的路径、模式和版本。 |
| `app version` | 返回 CLI 版本、架构和 API 版本。 |
| `capabilities` | 返回命令和参数树。 |
| `completion powershell` | 输出适用于两个入口的 PowerShell 补全脚本。JSON 模式将脚本放在 `data.script`。 |
| `schema [<命令组> [<子命令>]]` | 返回选定命令的参数及 JSON Schema。 |
| `init` | 独占。必须使用 `--data-dir`，在空目录创建配置、影视库和初始版本。 |
| `config list` | 读取受管设置和值。 |
| `config get <key>` | 读取单个设置、类型和生效时机。 |
| `config plan --file <路径或-> [--dry-run]` | 在线保存设置计划。输入类型为 `config.update`，预演可只读。应用后可生成反向计划。 |
| `source list` | 读取已配置来源、类型和启用状态。 |
| `source get <id>` | 读取一个来源及非敏感配置。 |
| `source test <id>` | 读取本地目录或联网验证 WebDAV。需要该源的读取权限。 |
| `source add --type local --name <名称> --path <绝对目录>` | 在线。配置本地来源并返回来源 ID。 |
| `source add --type webdav --name <名称> --url <DAV入口> [--username <用户名>]` | 在线。配置 WebDAV 来源档案。密码通过 `secret set` 保存。 |
| `source plan --file <路径或-> [--dry-run]` | 保存或预演 `source.update` 计划，负载使用字符串 `id` 和 `changes`。字段为 `name`、`enabled`、本地 `path` 或 WebDAV 的 `url`、`username`。 |
| `secret status (--source <id>\|--tmdb)` | 读取凭据是否存在。 |
| `secret set (--source <id>\|--tmdb) (--interactive\|--stdin)` | 在线。通过掩码提示或 stdin 把单行 UTF-8 秘密写入 Windows 凭据管理器。 |
| `root list [--source <id>]` | 读取扫描根和启用状态。分页。 |
| `root add --source <id> --path <逻辑路径> --name <名称> [--type movie\|tv\|mixed]` | 在线。添加扫描根，默认 `mixed`，逻辑路径 `/` 指整个来源。 |
| `root plan --file <路径或-> [--dry-run]` | 保存或预演 `root.update` 计划，负载使用整数 `id` 和 `changes`。字段为 `name`、`enabled`、`path` 和 `type`。 |

来源与扫描根编辑保留原 ID，预览的 `impact.requiresOffline` 指示是否需要退出 GUI。两类对象都可在线改名，本地来源与扫描根也可在线重新启用。更换已有来源的位置或账号要求源下无扫描根、WebDAV 凭据未录入。扫描根改路径或类型要求根内无已有资源、绑定、封面或待处理扫描记录。已有目录可通过新增来源或扫描根保留。

`mcp.autonomyLevel` 支持 `balanced`、`confirm-all-writes` 和 `high`。缺项时为 `balanced`，无效值可在 GUI 或直接 CLI 保存新值修复。以 `config get mcp.autonomyLevel` 读取当前值。用 `history status --json` 的 `revision` 作为设置计划的 `baseRevision`，设置 `schemaVersion` 为 `1`、`kind` 为 `config.update`，并在 `payload.changes` 中提供 `{"key":"mcp.autonomyLevel","value":"confirm-all-writes"}`。通过 `config plan --file` 保存后，以 `plan apply <plan-id>` 提交。该设置约束 MCP 发起的写入，用户直接调用 CLI 仍按原有命令契约执行。

## 影视库

| 命令 | 操作与结果 |
| --- | --- |
| `library list [--source <id>] [--root <id>] [--kind movie\|tv] [--year <年份>] [--include-sources]` | 读取已收录作品。分页。`--include-sources` 额外返回符合筛选条件的来源 ID 和扫描根 ID。 |
| `library search <标题> [--source <id>] [--root <id>] [--kind movie\|tv] [--year <年份>] [--include-sources]` | 按标题和可选类型、年份查询本库。分页。类型和年份在分页前筛选。 |
| `library get <workIdentity>` | 读取作品详情。 |
| `library pending [--source <id>] [--root <id>]` | 读取待整理资源。分页。 |
| `library stats` | 读取库、作品、资源和待整理的数量。 |
| `library scan --root <id> [--wait]` | 在线。完整枚举本地或 WebDAV 后发布新一代资源。每批最多 256 条，最后处理缺失记录。 |
| `library scrape --root <id> [--limit <1–100>] [--wait]` | 在线。默认最多检查 50 条候选，优先使用明确的 TMDB ID。带括号年份的电影文件名和带 `S01E01` 的剧集文件名可查询标题候选。只有季集号的文件可从作品目录取名，例如 `剧名/Season 01/S01E01.mkv`。标题匹配入库后进入待整理。 |
| `metadata get <workIdentity>` | 读取当前库内作品资料。 |
| `metadata search <标题> [--type movie\|tv]` | 联网查询 TMDB 候选，需要已配置的读取令牌。 |
| `metadata plan --file <路径或-> [--dry-run]` | 在线。支持 `metadata.confirm` 和 `metadata.correct`。候选缺失时可明确设置 `fetchMissingTmdb: true`，从 TMDB 读取所选作品和季集。可用 `history revert` 撤销绑定及清单变更，导入的资料继续保存在库中。 |
| `metadata manual-create --file <路径或-> [--dry-run]` | 独占录入手工作品并绑定待整理资源。用 `metadata.manual-create` 输入，预演可只读。 |
| `episode list <workIdentity> [--source <id>]` | 按季、集读取已入库的可用和缺失版本数量。季 0 为特典。分页。 |
| `resource list <workIdentity> [--source <id>] [--root <id>] [--season <季号> [--episode <集号>]]` | 读取集数、来源、根、资源、特典分类和目录可用性。分页。季 0 包含有分集编号的特典。 |
| `relation list <workIdentity>` | 读取已确认的本库关系，方向相对于所查作品。分页。 |

## 播放列表、计划与任务

| 命令 | 操作与结果 |
| --- | --- |
| `playlist list [--source <id>]` | 读取列表 ID、名称、来源与条目数。分页。 |
| `playlist get <id>` | 读取列表头和按播放顺序展示的条目。分页。 |
| `playlist export <id> --file <新文件>` | 读取本地或 WebDAV 自定义列表，生成可导入的 `playlist.create` 计划。动态跟随范围以导出时的可见条目为准。 |
| `playlist plan --file <路径或-> [--dry-run]` | 在线。支持 `playlist.create`、`playlist.rename`、`playlist.reorder`、`playlist.delete`。 |
| `plan get <plan-id>` | 读取计划范围、预览或确认摘要。 |
| `plan apply <plan-id> [--confirm <摘要>]` | 应用已保存计划。来源与扫描根编辑以 `impact.requiresOffline` 为准，灾难恢复需要独占。删除和恢复需校对确认摘要。 |
| `request get <UUID>` | 读取已落盘的写入回执。 |
| `task list` | 读取在线和独立任务及其状态。分页。 |
| `task get <UUID>` | 读取任务状态、计数及结果。 |
| `task wait <UUID>` | 等待现有任务结束，等待超时可继续查询。 |
| `task cancel <UUID>` | 请求在安全边界取消正在运行的 CLI 任务。建议在另一个终端执行。 |
| `task resume <UUID>` | 在线。重新执行中断、取消或失败的扫描或刮削。已提交结果可通过原 UUID 查到。 |

`--file -` 从 stdin 读取一份 UTF-8 JSON。手工建档和计划示例见[教程](tutorial.md)。

GUI 持有数据根时，扫描和刮削在任务记录创建后返回 `jobId`，可用 `--wait` 或 `task wait` 等待结果。每个 GUI 进程同时运行一个 CLI 任务，取消在安全边界生效。独立运行时，当前终端负责完整任务。

扫描的 `task get` 结果包含 `publishedFiles`、`newlyMissing` 和 `batches`。部分发布后使用原 `jobId` 续跑，CLI 会重新枚举并核对同一份清单，跳过已发布的批次。清单或扫描根发生变化时返回冲突，可撤销已发布的扫描组或发起新扫描。

## 历史与恢复

| 命令 | 操作与结果 |
| --- | --- |
| `history status` | 读取全局 revision 和当前提交号。 |
| `history log` | 按新到旧读取提交。分页。 |
| `history show <commit-id>` | 查询单次提交的前后值和结果。 |
| `history diff <from> <to>` | 按版本范围读取提交和变更。分页。 |
| `history revert <commit-id 或 job-id> [--dry-run]` | 为播放列表、受管设置、来源或扫描根编辑、人工确认和校正生成反向计划。扫描可按任务 ID 或任一批次的提交 ID 撤销整组，应用时校对确认摘要。 |
| `history checkpoint --name <名称>` | 在线。将一致快照保存在数据根的 CLI 检查点目录。 |
| `backup create --file <新ZIP>` | 在线。导出同一修订的主配置和影视目录，排除凭据与媒体文件。 |
| `backup verify <ZIP>` | 校验清单、文件摘要和 SQLite。可独立于数据根运行。 |
| `backup restore <ZIP> [--dry-run]` | 为同一个数据根准备恢复计划。提交前必须退出 GUI 并确认摘要。 |
| `recover status`、`recover check` | 查看中断的本地写入和可执行恢复动作。 |
| `recover run [--dry-run]` | 恢复可识别的配置或凭据操作。实际写入需要独占。 |

扫描组撤销会恢复旧资源的扫描字段和可用性。扫描新增资源会保留行 ID，已有人工绑定或固定播放列表引用的新增资源保留可用，其他新增资源标记为缺失。遇到更新的扫描代际或扫描字段发生冲突时拒绝撤销。

JSON 的顶层包含 `apiVersion`、`requestId`、`ok`、`status`、`data`、`revision`、`commitId`、`warnings` 和 `guiSync`。失败时读取 `error.code`、`error.details` 和 `error.hint`。

| 退出码 | 含义和代表错误 |
| --- | --- |
| 0 | 查询、提交或任务请求成功 |
| 1 | 程序、本地文件系统或数据库运行错误 |
| 2 | 参数无效或功能未开放 |
| 3 | 文件、对象或数据根找不到 |
| 4 | revision、游标、来源或请求 ID 冲突 |
| 5 | 目录锁忙、超时或提交结果待核实 |
| 6 | 网络或远程认证失败 |
| 7 | 拒绝访问、只读或需要确认 |
| 8 | 数据库或协调协议不兼容，或需要启用 CLI |
| 9 | 完整性检查失败或需要恢复 |
| 10 | 任务取消或未完成 |
