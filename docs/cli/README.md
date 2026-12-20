# StreamPath CLI

StreamPath CLI 是 Windows x64 上的影视库命令行工具。它可以读取作品、资源和播放列表，也能在已启用 CLI 协调的数据目录中配置来源、扫描本地或 WebDAV 媒体、补充作品资料、管理播放列表和验证备份。

`1.0.0` 支持 Windows x64。可使用独立 CLI 包、StreamPath 桌面便携包或附带 CLI 的桌面安装包。本页命令及下方教程以正式版 `1.0.0` 为基准。

`stream-path.exe` 和 `spc.exe` 提供同一套命令。默认输出可读列表，`--output table` 显式选择终端表格，`--output json` 或 `--json` 适用于脚本。

```powershell
spc --help
spc --data-dir 'D:\StreamPath\stream_path_data' doctor
spc --data-dir 'D:\StreamPath\stream_path_data' playlist list --output table
```

Windows x64 便携包解压后即可运行。桌面便携包中的 `stream-path.exe`、`spc.exe` 和 `streampath_cli.dll` 与 `streampath.exe` 同目录，可在该目录运行 `./spc.exe --help`。独立使用时，将包内运行库与所使用的命令入口保留在同一目录。附带 CLI 的安装版可选加入当前用户的 PATH。启用数据目录的 CLI 协调后，桌面应用运行期间也可修改受管设置、管理播放列表、新增或重命名来源与扫描根、启动扫描或刮削、确认待整理匹配并创建一致备份。

- [详细教程](tutorial.md)包含构建、首次启用、数据目录和完整操作示例。
- [命令参考](commands.md)说明在线能力、文件输入、退出码及可撤销范围。
- [脚本与 AI 操作指南](automation.md)提供从查询、预演到复查回执的操作流程。
