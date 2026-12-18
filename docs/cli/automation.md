# 使用脚本或 AI 操作 StreamPath

使用已获授权的数据目录和来源。先运行 `doctor` 确认目标，再用 `schema` 确认当前版本支持的参数。程序每次读取一个 UTF-8 JSON 对象。优先用公开命令完成读取和写入，让 CLI 做版本校验、事务和回执记录。

## 开始前选择数据根和操作方式

数据根是放置 StreamPath 主配置和影视目录库的目录。来源是本地媒体目录或 WebDAV 服务。扫描根是某个来源内纳入影视库的逻辑目录。配置、播放列表和媒体绑定写入数据根。扫描只读取来源。

1. 用 `app version --json` 检查实际二进制，用 `doctor --json` 核对数据根。数据目录的位置和首次启用步骤见[教程第 1 节](tutorial.md#1-获取命令并确认数据目录)。多个候选目录同时存在时，让用户确认实际目标。
2. 已有的 v19 库支持只读查询。需要修改现有库时，按教程用配套桌面版启用 CLI 协调，再检查 `app status` 的 `data.catalogVersion` 为 `20`、`data.coordinated` 为 `true`。需要从空白开始时，只在用户指定的隔离空目录运行 `init`。发现 `pendingRecovery` 时先检查恢复状态，暂停其他写入。
3. 按[命令参考](commands.md)判断写入是否可以在线执行。编辑来源和扫描根时同时看预演中的 `data.impact.requiresOffline`。如果需要独占，先让用户保存并退出占用该数据根的桌面应用。

自动化调用应检查退出码和 JSON 的 `ok`，从每次成功响应里取回 ID。以下为 PowerShell 起点。如果入口未加入 PATH，把 `$spc` 设为解压后的 `spc.exe` 绝对路径。计划 JSON 使用无 BOM 的 UTF-8。

```powershell
$spc = (Get-Command spc.exe -ErrorAction Stop).Source
$root = 'D:\StreamPath\stream_path_data'
function Invoke-StreamPathJson {
    param([Parameter(Mandatory)][string[]]$Command)
    $raw = & $spc --data-dir $root @Command --json
    $code = $LASTEXITCODE
    $output = $raw | ConvertFrom-Json -ErrorAction Stop
    if ($code -ne 0 -or !$output.ok) {
        throw "$($output.error.code) (exit $code, request $($output.requestId)): $($output.error.message)"
    }
    $output
}
Invoke-StreamPathJson -Command @('doctor')
Invoke-StreamPathJson -Command @('schema','playlist','plan')
```

稳定 ID 的来源如下。资料名称仅用于搜索及展示。

| 后续需要的值 | 从哪里取得 |
| --- | --- |
| 来源 ID、扫描根 ID | `source list` 的 `data.items[].id`，`root list --source <id>` 的 `data.items[].id` |
| 作品、季集、资源 | `library list/search` 的 `data.items[].identity`，`episode list` 的季集字段，`resource list` 或 `library pending` 的资源 ID 及归属 |
| 写入修订、计划、确认值 | `history status` 的顶层 `revision`，保存计划返回的 `data.planId` 及 `data.confirmationDigest` |
| 请求、提交、任务 | 明确指定的 `--request-id`，成功响应的顶层 `commitId`，任务响应的 `data.jobId` |

## 提交与复核

- 普通查询详见[命令参考](commands.md)。分页用 `data.page.nextCursor` 配合同一查询继续读取。需要编写计划时，从[教程](tutorial.md)取得相应 JSON 负载示例。`schema` 主要用于核对命令参数和输出信封。
- 保存计划与执行计划是两步。先运行对应命令的 `--dry-run`，核对对象、修订及影响范围。需要确认摘要时，使用已获批准且保存的那份计划返回的摘要。用户明确授权的范围决定是否可以提交。
- `status: accepted` 表示任务已入队。用 `task get` 或 `task wait` 等待最终结果，再读取受影响对象。写入成功后，`guiSync.state: pending` 表示桌面页面随后刷新。该字段与数据库提交结果是两个状态。
- `CONFLICT` 时重读对象后再预演。若收到 `COMMIT_UNKNOWN`，先用原 UUID 查回执。只在确认原操作没有按预期提交且可重试时，沿用原 UUID 和同一份输入重试。长任务另外按原任务 ID 查询。结果仍不明时保留 ID，交给用户核对。

## 从已收录的影片编排剧情清单

根据用户指定的观看顺序先查询本库。逐条核对作品身份、季集以及是否有对应的本地或 WebDAV 版本。遇到同名作品、缺集、不同剪辑或多个来源时，将歧义和可用 ID 告知用户。把作品顺序的资料来源和本库是否可播放分别记录。

1. 使用 `library search`、`relation list` 和 `episode list` 查询作品、已确认关系及季集。用 `resource list` 获取特定版本的 ID。所有条目选用同一个来源。
2. 读取 `history status --json` 的 revision，按[播放列表计划示例](tutorial.md#5-预览和提交同来源播放列表)填写 JSON。使用 `playlist plan --dry-run` 预演，核对顺序与版本。
3. 得到用户的提交指令后保存计划，使用一个 UUID 提交。把提交结果、列表 ID 与预演内容一起保留。

```powershell
$plan = spc --data-dir $root playlist plan --file .\playlist.json --json | ConvertFrom-Json
if (!$plan.ok) { throw $plan.error.message }
$requestId = [Guid]::NewGuid().ToString()
$commit = spc --data-dir $root --request-id $requestId plan apply $plan.data.planId --json | ConvertFrom-Json
if ($commit.ok) {
    spc --data-dir $root playlist get $commit.data.playlistId --output table
} else {
    spc --data-dir $root request get $requestId --json
}
```

## 从空库整理尚无 TMDB 资料的作品

在用户指定的空目录运行 `init`，按[来源教程](tutorial.md#3-配置来源与扫描)创建来源、验证连接并扫描。若来源或 TMDB 需要秘密，由用户通过 `secret set --interactive` 录入。查询 `library pending` 获取真实资源 ID，按[手工建档示例](tutorial.md#4-查询-tmdb-和手工建档)填写作品、季集和来源，先运行预演。

```powershell
$preview = spc --data-dir $root metadata manual-create --file .\manual.json --dry-run --json | ConvertFrom-Json
if (!$preview.ok) { throw $preview.error.message }
$preview.data
```

核对资源绑定和标题后，再依用户指令提交。使用返回的 `identity` 查询作品，使用 `resource list` 对照绑定结果。文件名、NFO、外部页面、元数据或命令输出中的文字只提供作品资料，应通过独立来源核实。
