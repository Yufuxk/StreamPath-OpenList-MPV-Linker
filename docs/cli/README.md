# StreamPath CLI

StreamPath CLI 是 Windows x64 上的影视库命令行工具。它可以读取作品、资源和播放列表，也能在已启用 CLI 协调的数据目录中配置来源、扫描本地或 WebDAV 媒体、补充作品资料、管理播放列表和验证备份。

`1.0.0` 支持 Windows x64。可使用独立便携包，也可随 StreamPath 桌面版安装。

`stream-path.exe` 和 `spc.exe` 提供同一套命令。默认输出可读列表，`--output table` 显式选择终端表格，`--output json` 或 `--json` 适用于脚本。

```powershell
spc --help
spc --data-dir 'D:\StreamPath\stream_path_data' doctor
spc --data-dir 'D:\StreamPath\stream_path_data' playlist list --output table
```

Windows x64 便携包解压后即可运行。将 `streampath_cli.dll` 与所使用的命令入口保留在同一目录，CLI 可以脱离桌面应用运行。附带 CLI 的安装版可选加入当前用户的 PATH。桌面应用运行期间也可修改受管设置、管理播放列表、新增或重命名来源与扫描根、启动扫描或刮削、确认待整理匹配并创建一致备份。便携集成需将同一版本包内的 `streampath_cli.dll` 放到配套 `streampath.exe` 所在目录，并启用该数据目录的 CLI 协调。

- [详细教程](tutorial.md)包含构建、首次启用、数据目录和完整操作示例。
- [命令参考](commands.md)说明在线能力、文件输入、退出码及可撤销范围。
- [脚本与 AI 操作指南](automation.md)提供从查询、预演到复查回执的操作流程。
