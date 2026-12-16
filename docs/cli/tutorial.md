# StreamPath CLI 使用教程

下文以 PowerShell 为例。命令参数同样适用于 CMD。在 CMD 中使用双引号包住含空格的路径，并用实际路径替换示例中的变量。

Windows PowerShell 5.1 中，如果管道读出的中文或日文有乱码，先在当前终端运行 `[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)`。PowerShell 7 可直接读取 UTF-8。

## 1. 获取命令并确认数据目录

解压 CLI 便携包后，在 PowerShell 中设置 `$spc = (Resolve-Path .\spc.exe).Path`。源码构建要求 Windows x64、Rust MSVC 工具链和 Visual Studio C++ 构建工具。在项目根目录运行以下命令。

```powershell
Push-Location cli
cargo build --release --locked --target x86_64-pc-windows-msvc
$spc = (Resolve-Path '.\target\x86_64-pc-windows-msvc\release\spc.exe').Path
Pop-Location
& $spc app version
& $spc --help
```

使用了 `CARGO_TARGET_DIR` 时，在指定目录的 `x86_64-pc-windows-msvc\release` 下查找 EXE。两个入口可任选其一。

需要 PowerShell 参数补全时，可以用 `spc completion powershell` 生成补全脚本。该脚本同时注册 `spc` 和 `stream-path`。

Windows 安装版的数据根通常位于 `%LOCALAPPDATA%\StreamPath\stream_path_data`。便携版通常使用与 GUI 同处一目录的 `stream_path_data`。使用独立的 CLI 或存在多份库时，建议每次显式指定数据根。先运行 `doctor`，核对返回的目录、数据库版本和协调状态。

```powershell
$root = 'D:\Media Tools\StreamPath\stream_path_data'
& $spc --data-dir $root doctor --json
& $spc --data-dir $root app status
```

创建隔离数据目录时，向 `init` 提供一个空目录或尚不存在的绝对路径。它会创建库、配置和初始版本记录。

```powershell
$lab = 'D:\StreamPath Lab\stream_path_data'
& $spc --data-dir $lab init --json
```

若要让配套 GUI 读取同一份新库，可将 `init` 的目标设为便携 GUI 同目录下的 `stream_path_data`。已有的未协调 v19 库可直接查询。需要写入现有库时，先退出桌面应用，再从配套版本运行 `streampath.exe --enable-cli`，进入影视库等待迁移完成。CLI 写入使用数据根锁，迁移前保留既有库快照。

便携集成时，把同一版本的 `streampath_cli.dll` 放在配套 `streampath.exe` 所在目录，再启动 GUI。随安装版提供的 CLI 支持勾选加入当前用户 PATH。若已有同名命令，可用 `Get-Command spc -All` 检查 PowerShell 的解析顺序，并用完整路径调用需要的版本。

启用协调后，设置、来源与扫描根新增、凭据、自定义播放列表、扫描和刮削均可在线操作。执行手工建档、检查点、备份或恢复写入前，退出使用该数据目录的 GUI。

## 2. 查看库数据与选择输出格式

```powershell
& $spc --data-dir $root root list
& $spc --data-dir $root library search '作品标题' --limit 20
& $spc --data-dir $root config list
& $spc --data-dir $root playlist list --output table
```

可读模式中的表格显示标题、来源、条目数和稳定 ID。后续查询请复制 ID。程序模式返回完整数据，包含原始名称和类型化字段。可将 stdout 直接交给 `ConvertFrom-Json`。

```powershell
$result = & $spc --data-dir $root playlist list --output json | ConvertFrom-Json
$result.data.items | Select-Object id, name, sourceId, itemCount
```

如果 `data.page.hasMore` 为真，在原命令上加 `--cursor $result.data.page.nextCursor` 获取下一页。数据变化导致游标过期时，从第一页重新查询。脚本可以用 `$LASTEXITCODE` 判断进程结果，并读取 JSON 的 `error.code` 和 `error.hint` 区分参数、冲突、锁占用和数据兼容问题。

## 3. 配置来源与扫描

一个来源可以拥有多个不重叠的扫描根。扫描根使用相对于来源的逻辑路径，`/` 表示整个来源。

```powershell
$local = & $spc --data-dir $lab source add --type local --name '本地动画' --path 'D:\Media\Anime' --json | ConvertFrom-Json
& $spc --data-dir $lab source test $local.data.id
$catalogRoot = & $spc --data-dir $lab root add --source $local.data.id --path '/' --name '动画' --type mixed --json | ConvertFrom-Json
& $spc --data-dir $lab library scan --root $catalogRoot.data.id --wait --json
& $spc --data-dir $lab library pending --root $catalogRoot.data.id --output table
```

WebDAV 地址填写服务器实际的 DAV 入口，录入密码后测试再添加扫描根。CLI 通过当前 Windows 用户的凭据管理器保存密码。

```powershell
$remote = & $spc --data-dir $lab source add --type webdav --name '动画 NAS' --url 'https://nas.example.com/dav/' --username 'media' --json | ConvertFrom-Json
& $spc --data-dir $lab secret set --source $remote.data.id --interactive
& $spc --data-dir $lab source test $remote.data.id
$remoteRoot = & $spc --data-dir $lab root add --source $remote.data.id --path '/Anime' --name '网络动画' --type mixed --json | ConvertFrom-Json
& $spc --data-dir $lab library scan --root $remoteRoot.data.id --wait --json
```

把示例地址、账号和远端路径替换为实际值。CLI 只读取源目录和文件清单。扫描在完整枚举成功后才发布新一代资源结果。认证错误、断网或目录响应不完整时保留此前库记录。`library stats` 可以查看已收录、已绑定、待整理和缺失数量。

独立模式中的扫描和刮削在前台运行。在线模式由 GUI 后台执行任务，默认返回任务 ID，带 `--wait` 时等待结果。也可以先指定请求 UUID，再从另一终端用同一 UUID 查询或取消任务。

```powershell
$job = [Guid]::NewGuid().ToString()
& $spc --data-dir $lab --request-id $job library scan --root $catalogRoot.data.id --wait
& $spc --data-dir $lab task get $job --json
```

执行期间可在另一终端通过 `task cancel <任务 UUID>` 请求取消。中断任务可用 `task resume <任务 UUID>` 安全重跑这一代枚举。

## 4. 查询 TMDB 和手工建档

使用自己的 TMDB API 读取访问令牌。搜索会按库内元数据语言查询 TMDB，并返回候选的作品 ID、类型、标题和年份。

环境需要代理时，可为执行 CLI 的进程配置 `HTTPS_PROXY`。在线刮削使用启动 GUI 时继承的环境。

```powershell
& $spc --data-dir $lab secret set --tmdb --interactive
& $spc --data-dir $lab metadata search '作品标题' --type tv --output table
& $spc --data-dir $lab library scrape --root $catalogRoot.data.id --wait --json
```

当前自动刮削优先处理路径中有明确 `[tmdb-123]` 标记的文件，剧集还需明确的 `S01E01` 季集号。类别和资料无法确认的条目继续显示在待整理页。用户可以手工建档，使用 `manual:<UUID>` 保存没有 TMDB 条目的作品。

从 `library pending --json` 获取未绑定资源的 `sourceId`、`rootId`、`id`。从 `history status --json` 获得当前 revision。以下是保存到 `manual.json` 的示例。

```json
{
  "schemaVersion": 1,
  "kind": "metadata.manual-create",
  "baseRevision": 0,
  "payload": {
    "type": "tv",
    "title": "资料缺失的作品",
    "originalTitle": "原始作品名",
    "year": 2024,
    "overview": "经核对后填入的简介",
    "seasons": [{"season": 1, "episodes": [{"episode": 1, "name": "第 1 集"}]}],
    "resources": [{"sourceId": "local:example", "rootId": 1, "resourceId": 101, "season": 1, "episode": 1}]
  }
}
```

```powershell
& $spc --data-dir $lab metadata manual-create --file .\manual.json --dry-run --json
$work = & $spc --data-dir $lab metadata manual-create --file .\manual.json --json | ConvertFrom-Json
& $spc --data-dir $lab library get $work.data.identity --json
```

手工建档需要尚未绑定的资源。CLI 会检查来源、根目录和季集号，避免覆盖其他作品的现有绑定。

## 5. 预览和提交同来源播放列表

本节适用于协调目录。GUI 已加载配套桥接 DLL 时可以在线执行播放列表计划和提交，也可退出 GUI 后独立执行。先用 `history status --json` 查询当前 revision，再从实际库中查到影片身份、季集或资源 ID。列表的全部条目应属于一个来源。

```powershell
$base = (& $spc --data-dir $root history status --json | ConvertFrom-Json).revision
& $spc --data-dir $root library search '作品标题' --json
& $spc --data-dir $root episode list 'tmdb:tv:123' --output table
& $spc --data-dir $root resource list 'tmdb:tv:123' --json
```

将下面的示例保存为 UTF-8 的 `playlist.json`。用上一步的 revision、来源 ID 和作品或资源 ID 替换示例值。数组顺序就是观看顺序。

```json
{
  "schemaVersion": 1,
  "kind": "playlist.create",
  "baseRevision": 0,
  "payload": {
    "name": "剧情观看順序",
    "sourceId": "local:example",
    "items": [
      {"kind": "episode", "workIdentity": "tmdb:tv:123", "season": 1, "episode": 1},
      {"kind": "movie", "workIdentity": "tmdb:movie:456"},
      {"kind": "resource", "rootId": 1, "resourceId": 101}
    ]
  }
}
```

先跑预演。核对条目、版本和顺序，再生成正式计划并提交。

```powershell
& $spc --data-dir $root playlist plan --file .\playlist.json --dry-run --json
$plan = & $spc --data-dir $root playlist plan --file .\playlist.json --json | ConvertFrom-Json
& $spc --data-dir $root plan get $plan.data.planId --output table
$commit = & $spc --data-dir $root plan apply $plan.data.planId --json | ConvertFrom-Json
& $spc --data-dir $root playlist get $commit.data.playlistId --output table
& $spc --data-dir $root playlist export $commit.data.playlistId --file .\playlist-copy.json --json
```

一个计划只应用一次。若 revision 过期或目标发生变化，重新查询实际状态并预演。导出生成可复审的 `playlist.create` 计划，包含当时的可见条目顺序。把文件中的名称和 revision 调整为目标状态再运行预演。在线提交结果中的 `guiSync.state: pending` 表示数据库已经提交，页面刷新由 GUI 处理。遇到结果不明时，使用 `request get <UUID>` 查同一请求的提交结果。

## 6. 查历史和撤销

使用 `config plan` 批量预览支持的设置变化。用 `config list` 查询键名、当前值和生效时机。将以下示例存为 `config.json`，用 `history status --json` 返回的 revision 替换 `baseRevision`。

```json
{
  "schemaVersion": 1,
  "kind": "config.update",
  "baseRevision": 0,
  "payload": {"changes": [
    {"key": "language", "value": "ja"},
    {"key": "appearance.accentColor", "value": "#BB4466"}
  ]}
}
```

```powershell
& $spc --data-dir $root config plan --file .\config.json --dry-run --json
$settings = & $spc --data-dir $root config plan --file .\config.json --json | ConvertFrom-Json
& $spc --data-dir $root plan apply $settings.data.planId --json
```

```powershell
& $spc --data-dir $root history log --output table
& $spc --data-dir $root history show $commit.commitId --json
& $spc --data-dir $root history revert $commit.commitId --dry-run --json
$undo = & $spc --data-dir $root history revert $commit.commitId --json | ConvertFrom-Json
if ($undo.data.requiresConfirmation) {
    & $spc --data-dir $root plan apply $undo.data.planId --confirm $undo.data.confirmationDigest --json
} else {
    & $spc --data-dir $root plan apply $undo.data.planId --json
}
```

播放列表和设置撤销会写入一条新的提交。如果后续操作改动了相同对象或设置，先查看冲突并重新规划。所有可用命令和参数请通过 `--help`、`schema` 和 `capabilities` 查询。

## 7. 创建和验证备份

退出使用该目录的 GUI，创建一个新的备份文件。当前备份包含同一 revision 的影视目录库和主配置，Windows 凭据及源媒体由各自的存储方式保留。文件校验会核对清单、SHA-256 和 SQLite 完整性。

```powershell
& $spc --data-dir $lab backup create --file 'D:\Backups\StreamPath-catalog.zip' --json
& $spc backup verify 'D:\Backups\StreamPath-catalog.zip' --json
```

恢复选择本数据根的备份。先预演，再确认影响范围和提交摘要，最后申请恢复。CLI 会先给当前数据创建检查点，并用一条新历史记录标记恢复。

```powershell
$file = 'D:\Backups\StreamPath-catalog.zip'
& $spc --data-dir $lab backup restore $file --dry-run --json
$restore = & $spc --data-dir $lab backup restore $file --json | ConvertFrom-Json
& $spc --data-dir $lab plan apply $restore.data.planId --confirm $restore.data.confirmationDigest --json
```

如果上次配置或凭据写入中断，先运行 `recover check --json`。输出显示待恢复时，关闭关联的 GUI，运行 `recover run --dry-run --json` 核对动作后，再执行 `recover run --json`。恢复按已提交或未提交的状态处理断点。
