# StreamPath MCP 使用说明

StreamPath MCP `1.0.0` 是 Windows x64 本地 stdio 服务。使用安装版、便携版或独立 MCP ZIP 中的 `streampath-mcp.exe`。独立使用时保留同一目录的 `spc.exe`、`streampath_cli.dll` 及附带的 DLL。配对 CLI 为 `1.2.0`／API `1`。客户端不需要在 PATH 中找到 `spc`。

## 接入客户端

在支持本地 MCP stdio 的客户端中，将服务命令设为 `streampath-mcp.exe` 的绝对路径，不传参数。Codex 可使用随包的 `client-example.toml`。DeepSeek Harness 中启用 MCP 客户端插件，并使用下面这组插件配置。修改示例路径后启动新会话。

```yaml
- insert:
    - id: streampath-mcp
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: streampath
        transport: stdio
        command: 'D:/Apps/StreamPath/streampath-mcp.exe'
        failOnStartupError: true
```

首次使用先调用 `get_context`，核对数据根、版本、桌面状态和当前自主权限。安装版数据根通常为 `%LOCALAPPDATA%/StreamPath/stream_path_data`，便携版通常为程序旁的 `stream_path_data`。发现多个根时，明确选择其中一个。普通业务工具需要传 `dataDir`。例如用 `search_library` 搜索同名作品，再用 `list_versions` 核对来源和固定资源。`describe_capability` 用于查看配套 CLI 的文档和当前工具清单。

## 写入、确认和回执

从桌面「设置 → 常规 → MCP 自主权限」或在终端直接管理 `mcp.autonomyLevel`。

| 设置 | 低风险写入 | 重要批量写入 | 高风险及离线独占 |
|---|---|---|---|
| 分级授权（默认） | 可自动执行 | 需要确认 | 需要单独确认 |
| 所有写入均确认 | 需要确认 | 需要确认 | 需要单独确认 |
| 高自主执行 | 可自动执行 | 范围明确时可自动执行 | 需要单独确认 |

片单和整理任务可先预演，再保存计划或提交。在线修改默认经已经运行的同根桌面桥接。应用退出后，该在线请求会拒绝执行。需离线独占时明确选择 `offline-exclusive` 并确认，操作期间同根桌面可能暂时无法启动。

支持表单的客户端在客户端内确认。其他客户端使用独立 Windows 确认窗口。全屏播放时可稍后切到确认窗口，超时或断开连接后本轮授权失效。凭据录入使用 CLI 另开的掩码窗口。

`planned` 表示已经保存计划。`committed` 表示业务提交完成。`accepted` 表示任务已受理，经 `get_tasks` 查看最终状态。`guiSync: pending` 表示桌面尚待刷新。出现 `COMMIT_UNKNOWN` 时先用原 `requestId` 调用 `get_receipt`，若有 `jobId` 则先查任务状态。账号状态未知时用 `inspect_source` 再次读取同一资源的账号状态。收到 `RECOVERY_REQUIRED` 时先用 `inspect_recovery` 诊断，实际恢复需另行确认。

## 版本与更新

`streampath-mcp.exe --version` 显示服务版本，`spc.exe app version --json` 显示配对 CLI 及 API。更新时同时替换 MCP、CLI 和附带的 DLL。对于有桌面 GUI 的数据根，使用同次发行的桌面程序和桥接 DLL。程序文件与 `stream_path_data` 分开保存。

从未附带 MCP 的桌面版本迁移时，安装版运行新版 Setup 覆盖安装，便携版解压新版程序文件并保留 `stream_path_data`。附带 MCP 的版本支持通过程序清单更新配套文件。
