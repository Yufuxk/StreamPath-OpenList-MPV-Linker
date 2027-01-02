# StreamPath 项目说明

本文是 StreamPath 的工程基线，面向维护者，说明当前实现、外部协议、兼容边界、测试方法与不可破坏的行为。
用户使用说明见 [README.md](../README.md)；ISO/BDMV 外挂字幕的命名与使用见
[ISO与BDMV外挂字幕命名与使用.md](ISO与BDMV外挂字幕命名与使用.md)。除这两份文档外，本文不引用其他文档，
相关实现细节直接写在对应章节。

## 目录

1. 技术基线（含 1.1 WebDAV BDMV 文件夹扩展）
2. 启动与模块关系
3. 统一配置与数据迁移
4. WebDAV 协议层
5. 外部播放器与 MPV（含 5.7 ISO/BDMV 外挂字幕）
6. 缓存控制系统
7. OpenList/AList 恢复
8. 界面行为（含 8.3 影院加载与空状态）
9. 测试与质量门槛
10. 构建和便携发布
11. 维护不变量

## 1. 技术基线

| 项目         | 当前选择                                                                                     |
| ---------- | ---------------------------------------------------------------------------------------- |
| 客户端        | Flutter 3.44.6、Dart 3.12.2、Windows x64                                                   |
| 状态管理       | `provider` / `ChangeNotifier`                                                            |
| WebDAV     | Dio 5.11，手动重定向与 XML multistatus 解析                                                       |
| 目录缓存       | Hive                                                                                     |
| 播放进度       | SQLite：`sqflite_common_ffi` + `sqlite3` Native Assets                                    |
| 外部播放器      | MPV 为主要目标，其他播放器走参数模板；WebDAV ISO 由固定 libbluray Bridge 解析，本地 ISO/BDMV 由受控 MPV `bd://` 入口播放 |
| Windows 集成 | `win32`、`super_clipboard`、`flutter_acrylic`、MethodChannel                                |
| 测试         | `flutter_test`、本地 HTTP 服务器、条件式实体 MPV 测试                                                  |

项目采用便携数据布局，不依赖当前工作目录。开发构建会从可执行文件路径向上定位
项目根；便携构建直接使用可执行文件所在目录。不可写时才回退系统应用支持目录。

### 1.1 WebDAV BDMV 文件夹扩展

`WebDavBdmvService` 从光盘根或 BDMV 入口生成仅含 BDMV/CERTIFICATE 子树的会话清单；限制同源、直接子项、路径、大小写冲突、层深、条数和总大小。`WebDavBdmv` 保存规范光盘根与原生结构 revision。播放仍经过 `IsoPlaybackService`，Title 使用现有 libbluray DLL 的 `bd_open_files` 回调接 MPLS/loopback，菜单通过 `WinFspDisc` 只读目录树接普通 MPV，capability 为 `winfsp-bdmv-v1`。Title 不要求 WinFsp；原 ISO 协议、路径与缓存键继续兼容。

蓝光非菜单播放可配置 `discTitleSelectionPolicy`。Full 为旧配置与新配置的默认值。Single 通过 Bridge 协议 v1 的可选 `mainFeatureVersion` 能力枚举候选，按光盘结构自动识别或由用户确认，歧义时可使用完整列表。已人工确认的选项仅在来源与版本匹配时直接解析目标 MPLS，沿用同一节目 ID、完整 Clip 时间线和播放参数。Adaptive 优先使用可验证的确认，按近期来源观测决定是否尝试 Single，无法可靠自动选择时提供完整列表。只有显式启用的本地蓝光标题播放才使用 Bridge 文件源，原生菜单及本地默认播放保持独立。DVD 不参与此策略。

`BdmvSource` 复用 WinHTTP Range、认证、If-Range 和取消机制；文件映射为对齐且留有间隔的内部地址区间，`BlockCache::extent_end` 使需求读取与预读停在文件尾。所有文件共享会话缓存预算与 worker；只对 M2TS 做流式预读，最多保留 8 个文件 HTTP source。此地址空间不是合成 ISO。打开时按需校验实际读取的文件。新鲜 PROPFIND 清单中的强 ETag 或有效 Last-Modified 随文件传入原生，以有序路径、类型、长度及版本生成 bdmv-manifest-v2 复合身份；全部非空文件版本可靠时复用结构缓存 schema 1，缺少可靠版本时冷解析并使用仅会话有效的字幕 revision。采用全清单版本作为依赖的保守超集，目录新增/删除、备份路径和同大小内容变更均影响身份；缓存依赖以完整清单为准。文件首次实际 Range 同时校验 206/范围/长度/版本并填充缓存，无版本时从该响应取得，必要时仅为当前文件补充 HEAD；同文件首次读取同步初始化，网络不占用跨文件 source 表锁。后续维持 If-Range 校验，首读版本与目录信息不符明确失败。远程目录不是事务快照，准备期间应保持盘片静止，实际读取遇到版本变化即失败。

BDMV 的小 extent 按实际字节预留及计费，条目上限 32,768，ISO 单文件按原块计费。标题冷枚举和菜单准备按 libbluray 的实际文件需求读取元数据，目录清单不触发整目录内容预取。完整可靠清单允许将已校验非 M2TS 小块保存到 `iso_structure/bdmv_metadata` 的 500 个固定槽位，身份含匿名来源键、完整清单版本、路径及区间，内容校验 SHA-256；正式文件与临时文件合计低于 256 MiB，碰撞按未命中处理。无可靠版本时不跨会话复用，清单仍要求刷新。

Full、菜单、DVD、本地光盘和满足供数要求的标题使用单路媒体预读。远程 Blu-ray 单标题平均字节率达到 8 MiB/s 时，在同一读取窗口代次连续两个至少 16 MiB 的稳定批次低于片源平均字节率才试行双路。两个相邻范围共用现有窗口、extent 和缓存预算，各自完成的块独立发布。实测吞吐至少提高 25% 才保留双路。首次收益不足后，累计完成至少 96 MiB 的稳定单路批次，并再次满足欠速条件，允许在本会话复测一次。429／503 响应触发串行补读被拒绝的范围，本会话转为单路。指标分别记录收益不足与 HTTP 拒绝次数。资源版本或数据校验失败沿用原错误路径。Seek 和退出取消同一旧代次的所有读取。

媒体库使用可空 `discRootPath`，保持旧 ISO 记录兼容。跨文件网络 wall-clock 并集和并发峰值目前无法精确合并，相关遥测返回 null；请求数、字节数、请求活跃时间及共享缓存数据仍可用。

BDMV 字幕发现与 Bridge 准备并行，在 Title 选择/MPV 启动前汇合；取消立即清理 Bridge 并阻止迟到结果启动，字幕发现停止后续请求，已发出的读取仍受原有超时约束。会话 disc-startup.json 记录方式选择到 Process.start 成功的时间、Title 人工选择等待与扣除后的处理时间。字幕发现范围、绑定与重新确认规则见 5.7。

支持范围为 Windows x64、未加密 Blu-ray。原生 HDMV／BD-J 菜单由用户选择的兼容 MPV 执行与渲染，StreamPath 提供数据、缓存和会话控制；不实现 AACS／BD+ 解密或完整盘片磁盘缓存。验证范围见第 9 节。

## 2. 启动与模块关系

Windows runner 在 Flutter、配置与数据库初始化前通过当前 Windows 会话中的命名 mutex 限制单实例，所有便携目录共用同一身份；自动重置事件保留启动期间的窗口激活请求。重复启动授权原实例获取前台后发出事件并退出，不进入 Dart 入口。原实例在首帧可见后处理激活，最小化时恢复，保留最大化状态，通过一次置顶与立即解除完成前置。互斥所有权在窗口及 Flutter 资源销毁后释放，异常退出后的 abandoned mutex 允许新实例接管。初始窗口按主显示器 DPI 缩放并居中于工作区，尺寸不超过可用区域；runner 源码以 UTF-8 编译。

`appearance.trayModeEnabled` 默认关闭。开启时标题栏叉号通过 `streampath/appearance` 请求 runner 在 Windows 通知区域注册应用图标并隐藏同一窗口。托盘打开操作与单实例激活共用窗口恢复。主窗口经系统或应用显示时，runner 撤下托盘图标并清除收起状态。显式退出使用 `WM_CLOSE` 收尾。隐藏窗口期间，应用状态层保留影视库和扫描调度器。托盘手动扫描与定时扫描共用普通扫描入口、互斥和目录筛选，手动请求独立于自动扫描开关和间隔。

启动顺序：

1. `WidgetsFlutterBinding` 初始化；
2. 迁移旧版平铺数据，迁移期间不启动数据库或日志写入；
3. 加载独立缓存过期配置和统一配置；配置必须先于 SQLite 完成，使旧进度迁移能够绑定到
   稳定 `profileId`，随后并行初始化目录缓存、视频/音频 SQLite、播放历史和个人媒体资产；
4. 初始化基础缓存策略、智能缓存配置、媒体元数据与聚合学习存储；
5. 初始化可降级的 ISO 远程播放服务、本地 Blu-ray 启动服务，并扫描远程 Bridge/MPV 双进程会话；文件系统不可用时只关闭对应模块；
6. 组装 `AppState` 与独立的 `AppearanceController`，根据地址和用户名是否完整决定自动连接或显示存储根目录/登录页；
7. 持久化为磨砂样式时在首帧前恢复窗口外观，避免窗口合成状态切换产生黑帧；默认样式不初始化窗口材质插件，恢复失败继续使用不透明主题。
8. 首屏整窗加载遮罩使用主题基础表面，跟随纯色、Acrylic、Mica 及明暗样式，玻璃效果复用已恢复的原生窗口材质；窗口控件位于遮罩上方。系统 Acrylic 首次显示时临时关闭 DWM 窗口过渡，显示后立即恢复。加载期保持页面构建和布局，正文及全局自定义背景使用相同的显示进度；加载期显示双行字标、静态短线、胶片和本地化状态文字。启动页首帧提交后最短展示 800ms，与影视库初始化并行。影视库就绪后以最小非零透明度提交正文与背景，待后续帧推进并满足最短展示时间后，正文与背景同步淡入，遮罩用 280ms 动画淡出，结束时释放遮罩子树。目录加载失败也释放遮罩并展示原错误提示。旧观看进度迁移一次读取各进度库的有效快照，按 profileId＋URL 匹配，临时点优先于正式点；单次导入按来源和规范化父目录复用目录缓存索引，保留最新快照的真实 href，索引在调用结束后释放。

主要目录：

```text
lib/
├─ core/                 常量、异常、路径、URL、Windows 剪贴板适配
├─ data/
│  ├─ local/             版本化配置、Windows 凭据、Hive、SQLite、播放历史
│  ├─ models/            服务器档案、WebDAV、播放器、OpenList、界面外观和统一配置模型
│  └─ remote/            WebDAV HTTP 客户端与 XML 解析
├─ domain/services/      WebDAV、视频/音频 MPV、独立 ISO Bridge、字幕/LRC、进度、诊断和 OpenList 恢复
├─ features/cache_control/
│  ├─ engine/            缓存策略纯计算
│  ├─ intelligence/      本地解释型建议器
│  ├─ monitor/           播放中内存、速度和卡顿监控
│  ├─ providers/         HTTP 媒体探测与系统内存探测
│  └─ store/             策略、元数据与学习数据持久化
├─ features/cache_expiration/
│  ├─ models/            可配置过期策略与边界收敛
│  └─ store/             独立 JSON 配置读写
└─ presentation/         登录、浏览、设置、会话界面与 AppState
```

## 3. 统一配置与数据迁移

`stream_path_config.json` 使用当前 `schemaVersion = 6`，保存服务器档案的非敏感字段、
活动档案 ID、播放器、字幕、排序、隐藏扩展名开关与列表、媒体中心、界面外观和显示语言配置。
同时保存 `mountedProfileIds` WebDAV 挂载 ID 列表、可选的 `disabledMountedProfileIds` 停用 ID 列表和 `localRoots` 本地根目录列表。停用 ID 属于已配置挂载，管理列表保留原顺序，可用来源过滤停用项。本地根使用稳定 `rootId`、显示名称、规范化绝对路径和启用状态，媒体中心以 `local:<rootId>` 隔离来源。
每个 `ServerProfile` 包含稳定且唯一的 `profileId`、名称、WebDAV 地址、账号、默认目录和
对应的 OpenList/AList 恢复配置。新档案使用随机 UUID；编辑地址或账号不得改变 ID。
旧配置迁移时将原活动档案加入挂载列表；新增挂载只引用已保存的档案 ID，移除挂载保留档案、凭据与媒体记录。每个已启用挂载使用独立的 `WebDAVService`，重启后进入网络存储时逐项验证。手动刷新验证对应档案的根目录，失败项留在列表中供重试。打开挂载时激活对应档案并复用浏览页，目录缓存和进度仍以 `profileId` 隔离。
旧单账号配置和旧双文件配置使用原有 `mediaSourceId` 算法生成“默认服务器”ID，使现有
收藏、访问索引和播放进度仍能归入同一来源。

`appearance.sidebarMode`／`appearance.sidebarCompact` 保留配置读写兼容，当前胶囊导航统一为普通页面常驻、影视详情自动收起。`appearance.directoryMemoryMode`
选择临时或持久目录记忆，默认临时。`NavigationLocationStore` 按 `profileId` 或
`local:<rootId>` 记录最后成功打开的相对目录及各分类最后来源。持久模式使用独立轻量 JSON，
目录导航不重写主配置和凭据；切回临时模式删除持久记录。挂载移除会清理对应位置记录。
文件夹分支先展示合并来源列表，打开具体来源时网络连接状态显示于对应来源；激活成功后进入浏览，失败时保留列表并提示错误。浏览控制器在构造时按显式目标、来源记忆、默认目录的优先级确定路径，并同步读取该路径的缓存列表与排序设置；后续加载沿用原有缓存和网络策略。

密码和 OpenList/AList Token 默认由 `WindowsProfileCredentialStore` 保存为当前 Windows
用户的通用凭据，目标名为 `StreamPath/server-profile/<profileId>`；主配置 JSON 不保存这些
字段。全局 `credentialStorageMode` 可以明确切换为 `portablePlaintext`，此时敏感字段直接
写入便携 JSON，并在配置成功提交后尝试删除对应 Windows 凭据。安全模式写入多个凭据时，
必须先保存旧值；任一写入或配置提交失败都回滚本次已改写凭据，不能留下“旧配置配新密码”
的混合状态。服务器与 OpenList/AList 基础地址解析时统一剥离 URL userinfo，不能借地址字段
绕过凭据存储边界。删除档案只在配置原子提交后清理不可达凭据。

`appearance` 缺失或样式值未知时按 `classic` 读取，因此旧配置和新安装
均继续使用原有不透明界面；磨砂背景不透明度限制为 60%～95%。材质偏好支持
`automatic`、`acrylic` 和 `mica`：旧版磨砂配置缺少材质字段时迁移为 `acrylic` 以保持
原有视觉，其他缺失或未知值按 `automatic` 读取，并在下次保存时写入新字段。
深色磨砂表面使用中性灰黑层级，表面透明度仍由原有不透明度设置控制。
`appearance.fontFamily` 可选，空值使用 Segoe UI，缺少的字形由系统字体补齐。Windows runner
通过 DirectWrite 的系统字体集合枚举字体族，有英文族名时优先作为设置值。启动时解析旧设置中的
GDI 字体名称，匹配到的字体族用于首次渲染，并随下次保存写入配置。
`appearance.fontWeightOffset` 记录公共界面字重档位，取值为 −2 至 2，默认 0。每档相对原字重增减 100，
标题、正文和辅助文字各自按基准调整。分级徽标与专用等宽编辑区域使用各自的字重。
`AppTheme` 统一公共界面字体、桌面文字层级、控件圆角、轻边界及 Hover/Pressed/Focus
状态，`SPButton`、`SPTile`、`SPDialog`、`SPNotice` 与 `SPToggleTile` 为常见入口提供一致外观。
控件圆角为 `AppTheme.controlRadius`（10px），区块为 `panelRadius`（16px），标准高度为 40px，页面水平留白为 24px。单行字段、下拉、按钮使用共享主题；辅助文字、错误及文字放大允许增高。`SPControlBar` 通过 `AppTheme.controlBarTheme` 统一文件夹、媒体中心和设置的控制栏，`SettingsGroupCard` 使用 16px 分组面板。暗色玻璃的控件描边为白色 10%，面板为 8%；无自定义背景的 Acrylic 控制栏采用旧版 #171D27、10%～20% 不透明度，自定义背景与 Mica 控制栏采用 #1A1C24 冷灰、25%～35% 不透明度；控制栏模糊为 sigma 24，分组面板保留 sigma 16；GlassSurface 先模糊背景再叠加表面颜色，阴影位于裁剪外。SPControlBar 最大宽度 1248px，宽窗为浮动岛，窄窗受页面约束。影视库主页和海报墙沿用连续的全局背景，在透明页头中左置库名选择器、右置 Fluent 操作图标，窄窗和放大字号下按可用空间换行。搜索框悬浮在右侧页头下方，来源与排序使用共享菜单，三个按钮的选中指示跟随浮层的开关。24px 库名与 18px 主页栏目标题共用正文左边线。待整理角标在数量大于零时显示。普通列表行不创建模糊。
界面图标由 `SPIcons` 统一映射到系统 `Segoe Fluent Icons`，并以 `Segoe MDL2 Assets`
兼容缺少 Fluent 字体的 Windows；设置导航等既有字形沿用 `SPGlyph`。图标继续继承原控件的
主题色或显式颜色，目录类型图标沿用各媒体类别的既有配色。返回按钮使用 `SPBackIcon`
绘制圆角矢量折线，继承 `IconTheme` 的尺寸、颜色和透明度；`AppTheme.actionIconTheme`
统一自动返回按钮，详情和播放列表共用同一图标。详情返回按钮空闲隐藏，滚动后保留 700ms，
鼠标进入按钮外侧 12px 区域或键盘聚焦时保持显示；显隐采用 180ms 透明度动画，位置固定。
`appearance.accentColor` 保存不透明 ARGB 颜色值，缺失或无效值读取为默认蓝色；字体与强调色分组提供蓝色、青色、绿色、青柠绿、黄色、橙色、粉色、洋红色、紫色和白色预设，保存后立即应用并在重启时恢复。`AccentColorPreset` 集中管理预设，`AccentColorController` 为 `AppTheme` 派生 primary、onPrimary、容器及相关固定色角色，后续预设或调色板直接提交颜色值。默认蓝色使用深邃宝蓝：暗色 #2563EB、浅色 #1142B2、前景白色，容器为暗色 #143A78（玻璃 #1A4A8C）／浅色 #DCE7FF；白色深色主题采用白底黑字，浅色主题采用可辨识的中性色。按钮、开关、焦点、滑块、进度及选中态复用 ColorScheme，错误和表面等语义色独立保留；白色强调色的进度条轨道使用中性色（暗色 #3A404A、浅色 #C6CCD5），其余强调色沿用 primaryContainer，已填充与未填充对比度至少 4.5。仅更改强调色不重设原生窗口材质；保存失败沿用外观回滚，材质启动恢复失败仍保留颜色选择。DWM 系统颜色通知不能覆盖用户选择的强调色。
共享 Switch 开启态使用单层圆角轨道，关闭态使用 1px 描边，颜色、布局、动画和键盘操作继续由原 Switch 与 AppTheme 管理。影视库空白右键菜单提供「刷新播放状态」，等待宿主恢复后逐来源调用 BrowserPage 的共享会话刷新入口，普通视频、远程 ISO 和本地光盘沿用各自状态同步链路；操作期间禁止重复刷新，背景选择仍保留独立菜单项。自绘标题栏的
窗口按钮保持客户区点击，拖动及窗口缩放由 Win32 命中测试处理，最大化按钮的 Snap Layout
悬停入口未接入。设置页仅构建当前分类，
输入框标签固定显示，分类切换时不执行标签位移动画。
`hiddenExtensionsEnabled`
缺失时按 `true` 读取，以保持旧配置原有过滤行为；关闭
开关只停止应用过滤，不清空 `hiddenExtensions`。
自动连接完整性只要求 `serverUrl` 和 `username` 非空，密码允许为空。OpenList 管理员
登录仍要求 Token，或同时提供管理员账号和密码；它与 WebDAV 空密码语义无关。

运行数据分为：

- `config/stream_path_config.json`：统一用户配置；
- `config/stream_path_config.json.bak`：最近一次可解析配置备份；
- `config/stream_path_config.json.migration-v*-*.bak`：跨版本迁移前的精确备份；
- `config/stream_path_config.json.migration-legacy-files-*.bak/`：旧双配置文件的原样备份目录；
- `config/stream_path_config.json.migrations.jsonl`：迁移时间、版本、结果与备份路径；
- `config/cache_policy.json`：确定性缓存策略；
- `config/cache_intelligence.json`：本地智能建议器模式和边界；
- `config/cache_expiration.json`：可重建缓存的过期时间；
- `cache/directory_cache/`：目录缓存；
- `cache/streampath.db`：按 `(profile_id, 无凭据 URL)` 分表存储正式播放进度与缓冲临时播放点；
- `cache/playback_history.json`：普通视频与 ISO 共用的最多两个下边栏继续播放会话；
- `cache/audio_streampath.db`：同样按档案隔离的独立音频播放进度；
- `cache/audio_playback_history.json`：最多两个音频继续播放会话；
- `cache/media_metadata.json`：媒体长度、时长、码率、ETag 等；
- `cache/cache_intelligence_learning.json`：匿名聚合样本；
- `library/media_library.json`：按匿名来源隔离的收藏、最近目录以及视频、音频、ISO 长期播放历史；
- `library/film_catalog.db`：永久影视根、作品、实际资源、目录归属、季缓存和人工季集关联；
- `cache/film_artwork/`：可重建 TMDB 图片及图片尺寸配置，不保存 API 凭据；
- 本地 ISO 会话记录在媒体库 ISO 历史中附带 `rootId`、相对路径、大小、修改时间、fingerprint 及 MPV 进程身份快照；旧记录缺少该字段时仍可读取；
- `cache/mpv-watch-later/`：MPV 原生续播文件；
- `cache/mpv-audio-watch-later/`：音频专用 MPV 原生续播文件；
- `cache/mpv-current-*`、`mpv-command-*`、`mpv-progress-*`：会话通道。
- `cache/mpv-audio-current-*`、`mpv-audio-command-*`、
  `mpv-audio-progress-*`：独立音频会话通道。
- `cache/iso_temp/<session>/`：ISO Bridge 会话的 M3U8、Lua、JSONL、状态/命令文件、脱敏双进程
  manifest 和 metrics；不得创建完整 ISO，MPV/helper 都明确退出后删除，身份无法证明时保守保留。
- `cache/iso_benchmarks/last-prepare-failure-title.json`／`last-prepare-failure-menu.json`：两种模式各保留最近一次 Bridge 准备失败的阶段、耗时、错误枚举、HTTP 状态及数值指标；不保存来源 URL、凭据或原始 stderr。
- `cache/iso_catalog.json`：以匿名 ISO 键保存 Title 顺序、选择结果和最后播放 MPLS。
- `cache/iso_watch_later/<匿名 ISO 键>/`：ISO 独立续播点，不与视频或音频进度混用。
- `diagnostics/streampath-diagnostics-*.json`：用户主动导出的脱敏诊断包。

控制台、stderr 和内部诊断日志固定使用英文，异常只记录英文 `error-type`，避免把面向用户的
本地化错误文案混入日志；界面提示和用户主动导出的诊断内容仍按现有本地化规则显示。

迁移已覆盖基础配置、智能缓存配置、学习数据、SQLite、历史、媒体元数据、MPV 状态、
命令、JSONL、播放列表、Lua 和 watch_later。目标存在时用户数据优先；单项失败保留
源文件并在下次启动重试。旧配置 JSON 结构错误时不会阻塞启动，也不会删除原文件。
统一配置保存使用临时文件原子替换，并保留最近一次有效备份；启动加载失败时依次回退
备份和默认值，损坏的主文件与备份均保留供人工恢复。任何跨版本迁移都必须先复制精确
备份，再写入新格式，并把成功或失败追加到迁移日志。备份失败时禁止开始迁移；高于当前
支持版本的配置必须拒绝解析；启动界面可以使用内置默认值降级显示，但本次进程禁止保存，
不能让旧程序覆盖新格式。迁移备份可能保留旧版或便携模式
的明文凭据，属于敏感回退材料。

### 3.1 服务器档案隔离

`profileId` 是多服务器数据隔离的唯一主键，不能再以当前用户名、可编辑地址或显示名称
代替。`WebDAVService` 使用它构造 Hive 目录缓存命名空间与访问型索引 `sourceId`；
`MediaLibraryStore` 的收藏、最近目录和长期历史使用同一来源 ID；视频和音频 SQLite 的
正式、临时进度表使用 `(profile_id, url)` 复合主键。播放器运行时在启动时捕获档案 ID，
即使随后切换活动档案，退出同步仍写回原档案。

登录页和文件夹页的添加来源弹窗都先对 WebDAV 候选档案执行强制根目录验证，成功后才
更新活动档案；添加来源弹窗同时把新档案登记进挂载列表。设置页只编辑当前活动档案的
OpenList 后台恢复与索引配置，档案的新增、编辑和挂载由添加来源弹窗完成。验证或配置
保存失败时保留旧活动配置与旧连接，不保存候选修改。档案默认目录只决定浏览页首次进入
的相对路径，不改变 WebDAV 根地址、播放列表和媒体 URL。

旧版 SQLite 升级到版本 3 时，把全部旧行绑定到已经迁移出的“默认服务器”ID，再建立
复合主键和更新时间索引。配置因此必须先于 SQLite 加载。目录缓存改用 `profileId` 后允许
形成缓存未命中并重新拉取，但旧访问快照与个人资产的来源 ID 继续可识别。

### 3.2 本地存储与来源边界

`mediaLibrary.sharingMode` 控制展示范围：`independent` 各来源独立，`networkShared` 汇总已启用网络来源，`localShared` 汇总本地挂载，`networkAndLocalShared` 分别汇总网络与本地（默认），`allShared` 合并本地与网络来源。设置页用四个按钮表示五种状态：网络和本地按钮可同时开启，独立与全部共享按钮切换到对应模式。共享媒体中心和底栏保留每条记录的原始 `sourceId`，进度读取、会话恢复及切集写回均使用该身份；切换模式不迁移数据库、不改写路径，现有按来源容量限制继续生效。跨来源打开条目复用对应 `BrowserPage`，网络连接仍先验证再激活。媒体中心来源筛选提供全部已挂载来源、单个来源以及由共享模式提供的本地和网络分组。页内批量清理作用于当前筛选范围。设置页确认清理后处理所有来源的旧媒体中心及影视库记录。清空继续播放保留最近播放与底层进度，清空最近播放同时移除对应续播入口。清空收藏覆盖影视作品及旧版收藏，最近目录用于旧媒体中心。

影视库主页与继续播放展开页共用 `catalog_preferences` 中按影视库来源视图保存的 `continue_display_order:<sourceId>` 偏好。偏好只含展示顺序所需的 `recordKey`，在筛选出可续播条目后应用。未参与排序的条目按最近播放追加。媒体中心、续播进度和播放队列使用原有数据。

本地蓝光历史的可选 `playbackBarDismissed` 只控制底栏可见性，独立于媒体中心的 `continueDismissed`。删除底栏仍核验并关闭对应播放器，但不删除媒体中心历史、Title 快照或续播点。蓝光播放方式按钮统一为带边框按钮，取消动作保持原样。

`AppShellPage` 使用四个懒创建的导航分支，按影视库、文件夹、媒体中心和设置顺序展示，默认选中影视库。`FoldersPage` 使用顶部页签分别展示网络存储、本地文件夹、媒体服务器与影视库目录管理，网络在左，默认网络；各页签保持各自状态与滚动位置，通过页内按钮进入既有 `GlobalSearchPage`，搜索结果在同一文件夹导航栈中打开原 `BrowserPage`，返回后保留搜索内容。`IndexedStack` 保留已打开的浏览路由及其播放监控；64px 导航区域内按整个窗口的垂直中心显示 56px、28px 圆角的胶囊玻璃底座，只保留四个图标按钮与本地化 Tooltip。普通页面固定显示，详情页面移除占位并收起侧栏，8px 左边缘支持鼠标与键盘唤出，沿用既有滑动与延迟收回动画。原配置中的 sidebarMode／sidebarCompact 字段保留序列化兼容，胶囊导航采用统一显示规则。文件夹页同时提供目录浏览与来源管理：网络列表保留点击连接、重试、编辑和浏览，WebDAV 挂载可移除；「添加网络存储」与 WebDAV 行编辑共用同一个来源弹窗，WebDAV 与 SMB／FTP／NFS 在同一入口选择类型，新增档案验证成功后登记挂载并成为活动档案；本地列表提供添加、编辑、启停和移除，SMB／FTP／NFS 与媒体服务器继续使用原来源管理控件。挂载列表底部按原共享设置展示持久化视频、音频与蓝光继续播放栏；停止的会话可进入对应 `BrowserPage` 续播，保留进程身份的会话先进入浏览页查看状态，删除时沿用定向终止安全检查。
胶囊侧栏复用 `FilmSegmentedControl` 的竖向图标布局，与橱窗横向标签共用黑色 0.6 半透明底色、16px 背景模糊、白色细描边及主题强调色浮动滑块；明暗主题与纯色／玻璃模式共用此控件外观，选中图标使用 colorScheme.onPrimary，其余为白色 0.7 透明度。四个 Fluent 图标、提示与导航回调保持，选中滑块以 300ms easeOutCubic 竖向移动，控件身份在导航布局切换时保留。侧栏滚动复用 `DirectoryScrollView.hideScrollbar` 与同一显式控制器。鼠标区域只覆盖胶囊本体；详情左边缘 8px 触发区只保留辅助功能标签，不显示提示浮层，与侧栏共同维持悬浮状态，移出后延迟 220 毫秒收回。窗口标题栏只显示右侧窗口控制，影视库主界面与详情采用透明背景，其他页面匹配 AppBar 合成色，导航区域使用相同的 Scaffold 底色，并将当前页头材质与底部分隔线延伸到窗口左边缘；页签分隔线由 AppBar 统一绘制，搜索及目录浏览路由按实际页头高度衔接。影视详情的窗口标题栏与返回按钮区域在所有滚动位置保持透明，返回和窗口控制按钮保留各自交互表面。影视库主界面使用最近作品背景及连续阅读渐变，覆盖整个窗口；胶囊叠在背景上，前景预留 64px 导航空间，页头与筛选区透明，作品与来源卡片以封面和文字展示。待整理页复用同一个 `FilmLibraryBackground` 与目录控制器背景状态，背景覆盖导航预留区域；前景预留 64px，采用 48px 透明页头和 16px 内容边距，主页、映射季集与刷新位于页头下方的可换行操作区。目录配置从文件夹页的影视库页签进入。网络与本地挂载列表的内容容器四角均为 14 像素圆角并裁剪列表内容。文件夹、媒体中心与设置根页采用 48px 标题栏，标题下的 SPControlBar 与正文共用 24px 最小水平留白。媒体中心页签、搜索、来源筛选和旧版入口宽窗同排，窄窗按可用宽度换行；文件夹页签与设置分类沿用既有导航，设置横向导航复用 DirectoryScrollView 的同一显式控制器。
网络与本地挂载列表的内容容器按条目高度收束，超出窗口时由页面滚动；挂载行使用无描边、高光和阴影的平面 `content` 表面。平铺浏览将上级目录作为独立导航行，普通条目继续使用虚拟网格。媒体中心只有一层页面底色；旧媒体中心空状态以紧凑图标及文字呈现，影视媒体中心的收藏／继续播放／最近播放空状态复用 `ImmersiveEmptyState` 面板，非空列表使用一层 `raised` 内容面；全局搜索未输入关键词时，使用搜索控件下方的宽幅 `ImmersiveEmptyState`，沿用待整理页的面板留白和说明文字层级。无匹配状态采用紧凑布局。各来源的客户端索引记录和服务端搜索状态位于设置「服务与索引状态」卡片。展开后读取已保存的索引统计，搜索期间的索引状态通过独立监听更新。全局搜索、待整理和播放列表读取失败使用底部短时通知。应用中的 SMB、FTP、NFS、Jellyfin 和 Emby 来源行在验证失败后显示行内重试。

侧栏四个入口使用居中的 24px Fluent 图标、48px 点击区域与蓝色圆形选中态，保留名称 Tooltip、键盘操作和选中状态语义。`AppState.filmDetailChrome` 保存当前分支的详情滚动进度，`filmLibraryActive` 标记影视库分支的沉浸窗口布局；切换分支和详情往返保持各自路由、目录与滚动位置。旧侧栏偏好字段继续使用原配置保存约定。

本地根目录通过文件夹页的本地文件夹页签添加。Windows runner 在 STA 线程使用 `IFileOpenDialog` 目录选择器并通过 MethodChannel 返回选择或取消，也允许直接输入绝对路径；保存前检查目录存在、可枚举并解析最终路径。每个根目录由 `local:<rootId>` 作为独立来源，目录内部只使用 `/` 分隔的相对路径；`.`、`..`、空段、根目录外的 junction/symlink 和删除后的路径均拒绝。

`LocalMediaSource` 按进入目录按需枚举，不递归扫描整棵磁盘；Windows 列表过滤带隐藏或系统属性的条目。视频调用 `ExternalPlayerService.launchLocal`，音频调用 `AudioPlayerService.launchLocal`，二者都跳过 WebDAV 认证、远程缓存和 OpenList 恢复；同目录音频只匹配本地 LRC 与封面。`LocalDiscPlaybackService` 独立生成受控 MPV 参数，ISO 使用文件路径，BDMV 使用包含 `BDMV`/`CERTIFICATE` 的光盘根目录；固定设备、`bd://menu`/`bd://longest`、私有 IPC 和退出策略，但保留用户所选 MPV 的配置、脚本与普通显示/音频参数。

本地媒体可进入收藏、最近目录和媒体库播放历史。ISO 会话记录附带本地根 ID、相对路径、文件大小/修改时间、fingerprint、MPV 进程身份和可用的 edition；菜单片头与菜单页不写入线性进度，进入稳定 Title 后才显示和保存续播，fingerprint 变化后旧位置失效。应用关闭时停止本地探活器并清空内存会话，但不会替用户终止播放器进程。真实 ISO/BDMV 的只读 Title 状态探测已通过，完整菜单交互仍需在目标 Windows/MPV 环境执行。

### 3.3 缓存生命周期

`CacheRetentionPolicy` 是各存储依赖的只读接口；具体 JSON 模型、设置页和文件存储位于
`features/cache_expiration/`。目录、进度、历史、元数据和界面都只依赖策略接口或其
提供函数，不反向依赖设置页。`cache_expiration.json` 提供五个整数配置：

- `directoryFreshnessMinutes`：目录内容新鲜期，默认 10，范围 1～1440 分钟；
- `directoryRetentionDays`：目录快照最大空闲期，默认 30，范围 1～3650 天；
- `directoryScrollRetentionMinutes`：目录滚动位置最大空闲期，默认 30，范围 1～1440 分钟；
- `playbackRetentionDays`：视频/音频进度、继续播放历史和 `watch_later` 保留期，默认
  365，范围 1～3650 天；
- `mediaMetadataRetentionDays`：媒体探测元数据保留期，默认 180，范围 1～3650 天。

配置缺失或损坏时使用上述默认值，越界值收敛到边界。系统时钟回拨时保守保留缓存，避免
误删。自动维护失败只保留旧缓存或形成缓存未命中，不能阻断浏览和播放。各存储在自然生命
周期点维护，禁止增加常驻全盘扫描定时器：

- 页面滚动位置使用 O(1) 的有界 LRU，最多 128 条，读取刷新空闲时间；
- Hive 目录快照最多 512 条，启动时清理，访问时间最多每小时落盘一次以限制写放大；
- SQLite 在启动、查询和显式维护时用索引清理旧进度；历史 JSON 首次加载时过滤非活动旧
  会话，仍带 PID 或 IPC 身份的会话不得自动删除；
- 应用启动时单次扫描视频和音频 `watch_later` 目录，MPV 启动和进度同步也会忽略并删除
  过期记录；批量检查采用 MD5 直查与单次目录扫描，不能按播放列表长度重复全目录扫描，
  全局扫描只识别恢复记录，不删除同目录的播放列表或脚本；
- 媒体元数据在串行队列中按时间和 1000 条容量上限维护。

`cache_intelligence_learning.json` 明确不实现自动过期，也不接受外部过期值；只有用户
主动执行“清理学习数据”才允许重置。普通缓存清理继续保留该文件。

### 3.4 诊断与非破坏性数据库维护

`DiagnosticService` 是诊断数据的唯一边界。一次运行分别产生 WebDAV 强制根目录验证、
播放器文件或 PATH、活动 MPV IPC 只读属性、OpenList/AList 公开设置 API、数据目录
创建/刷新/删除探针、视频/音频 SQLite `PRAGMA quick_check`、Hive 初始化与条目数量、
配置版本/迁移/凭据状态。各项独立收敛为 `DiagnosticItem`，单项失败不能中止其他检查。

导出格式是版本化 JSON 诊断包。服务器地址只能输出规范化 `origin` 与路径 SHA-256；
无效地址只输出整体摘要。档案 ID 与默认目录只输出摘要，不输出档案名称或用户名。摘要和
任意层级详情在序列化边界统一递归脱敏，移除已知密码/Token、Basic/Bearer、userinfo、
查询与签名参数。迁移记录只导出备份文件名，不能导出包含用户目录的绝对路径。文件先写
临时文件再原子改名；同一诊断结果重复导出时使用不冲突的新文件名。

`PlaybackProgressService.repairNonDestructive()` 先要求 `quick_check` 通过，再使用
`VACUUM INTO` 生成一致性备份，最后执行 `REINDEX` 和 `ANALYZE`，不得删除或改写进度
语义。数据库已经报告损坏时必须停止自动维护，交给人工恢复。界面入口还要求视频与音频
播放器全部停止，避免维护与退出同步竞争；同一秒重复维护生成不同备份文件。

### 3.5 展示层有限拆分边界

展示层继续使用 `provider` 和现有 `AppState`，不迁移状态管理框架，也不拆解稳定的 MPV
内部流程。当前仅建立以下边界：

- `DirectoryBrowserController` 持有目录、面包屑导航、排序、当前目录搜索、加载错误和请求
  代次，只依赖 `DirectoryRepository` 与配置存储。控制器的 `files` 始终保存完整目录；
  隐藏后缀、搜索和排序只派生 `visibleFiles`，播放列表、字幕、LRC、封面和媒体资产仍使用
  完整目录。
- `PlaybackSessionPresenter` 持有视频与音频下边栏会话、会话编号和轮询计时器，并阻止页面
  直接改写会话集合。MPV 状态同步、播放进度、异常恢复、进程控制及历史持久化仍沿用原有
  Service 和页面编排，不能因展示拆分改变事件顺序。
- `SettingsConfigDraft` 统一持有设置页尚未保存的输入值，负责在表单值与现有配置模型之间
  转换。服务器、播放、媒体中心、缓存、诊断、界面和基础设置分别使用独立表单组件，拥有
  独立的验证键、滚动控制器和页面存储键。配置保存顺序、凭据回滚、外观失败回退和缓存配置
  独立持久化语义仍由原提交链保证。

收藏、访问型索引、服务器档案、诊断与缓存配置继续使用已经独立的 Store/Service；禁止仅为
缩短文件或追求形式统一而增加新的业务层。

## 4. WebDAV 协议层

### 4.1 认证和重定向

`WebDavClient` 不在 Dio 实例上设置全局 `Authorization`。每个请求以 WebDAV 根地址
为原始来源，最多手动跟随 5 次重定向：

- 只接受 HTTP/HTTPS；
- 严格比较 scheme、host 和有效端口；
- 只有同源请求携带 Basic；
- 跨来源 GET 可以继续，但移除认证；
- PROPFIND 同源重定向保留方法、`Depth: 1` 和认证。

空密码编码为 `base64("username:")`。连接失败统一转为可展示的网络错误，登录页保留
地址、用户名和密码输入状态，用户可直接修改后重试。

登录验证必须调用 `verifyConnection()` 强制刷新根目录，禁止通过新鲜 Hive 缓存返回。
目录缓存键包含稳定 `profileId` 命名空间的 SHA-256，因此即使两个档案使用相同 WebDAV
地址和用户名，也不会读取彼此的目录快照；档案 ID 本身不以明文写入缓存键。

### 4.2 目录与 STRM

目录请求使用 `PROPFIND Depth: 1`，解析标准 DAV 命名空间和非标准前缀，名称缺失时
从 href 解码。目录自身条目按请求路径或同层同名目录识别，目录缓存读取时沿用同一规则；
浏览页将其显示为返回上级入口。宽窗口按名称、大小和修改时间显示，普通文件显示格式化大小；
网络文件夹的大小单元格显示短杠，本地文件夹按需异步计算包含子文件夹的递归总大小。
窄窗口把大小与时间收进条目副标题。浏览页可切换列表和平铺视图，平铺视图的每块下方显示简要时间与大小。
宽窗口的文件、文件夹和返回上级条目使用统一紧凑行高并垂直居中，窄窗口保留两行布局。
显示列表可按名称、时间或体积排序；播放列表始终使用后台自然名称正序，避免临时排序
改变切集顺序和历史索引。

浏览页当前目录搜索先应用隐藏后缀，再按文件名执行不区分大小写的包含匹配，最后沿用当前
排序；返回上级条目不参与匹配并始终保留。显示列表从后台全量目录派生，视频/音频播放列表、
字幕、LRC、封面与索引继续使用完整目录。关闭搜索恢复原目录滚动位置，任何目录切换都会
退出搜索。两个搜索输入框都复用登录和设置页的 `buildClipboardHistoryMenu`，全局
`ClipboardHistoryFix` 继续负责 Windows `Win+V` 注入兼容。

WebDAV 浏览页搜索框默认范围为“全部索引”，可切换回“当前目录”；输入至少
2 个字符并等待 400 毫秒防抖后，OpenList/AList 来源调用 `/api/fs/search`。该接口只读取
服务端已经建立的索引；普通 WebDAV 来源使用客户端目录索引。搜索使用当前 WebDAV
普通用户登录，以服务端权限和 `base_path` 限制结果；管理员 Token 不能用于搜索。索引结果
只保存名称、父路径和基础元数据，点击后必须进入真实 WebDAV 目录重新读取并核对条目，不能
直接把可能过期的索引路径交给播放器。关闭搜索、切换目录后范围恢复“全部索引”，且索引结果
不能改写控制器的完整 `files`。

文件夹页内搜索使用 `GlobalSearchIndex` 的独立 SQLite 数据库保存匿名来源 ID、相对父目录、
名称与文件夹标志。本地和普通 WebDAV 按来源逐目录建立索引；普通 WebDAV 只使用 Depth 1
列表，不读取文件正文。每个来源完成后在事务中替换旧条目，中途失败保留旧版完整结果。
OpenList/AList 优先使用服务端索引，失败时尝试客户端索引。搜索结果进入对应挂载的真实父目录，
再次核对名称并定位条目，不触发播放；移除挂载同时删除其客户端索引。

OpenList/AList 索引节点不保证提供文件修改时间。索引搜索继续在文件名下方显示完整父路径，宽窗口的
右侧“所在文件夹”列只显示直接父文件夹名称；不能把索引完成时间冒充文件修改时间，也不能为
每条结果追加 `/api/fs/get` 回源请求。当前目录列表继续显示 WebDAV `getlastmodified`，不受
该限制影响。

“设置 → 服务与连接 → 索引搜索与更新”提供手动更新和默认关闭的定时更新。两者只调用后台
索引管理 API；提交前读取 `/api/admin/index/progress`，服务端正在构建时跳过，进程内请求也
互斥。定时器启动或配置变更后先等待一个完整间隔，任务完成后才安排下一次，避免慢更新重叠。
更新间隔限制为 5～10080 分钟：表单拒绝越界值，配置反序列化和运行时调度再次钳制，手改
JSON 也不能低于 5 分钟。更新沿用 OpenList/AList 已配置的最大索引深度；StreamPath 不修改
服务端的索引类型或自动更新开关。管理员凭据只用于索引更新，搜索与更新身份严格分离。
若服务端未启用数据库索引或增量自动更新能力，界面只展示后台返回的失败信息，不能通过
清空后全量重建来绕过这一保护。

索引设置卡使用 `/api/admin/index/progress` 展示 `obj_count`、`is_done`、`last_done_time`
和服务端错误。OpenList 不提供总条目数，因此运行中使用不确定进度条，不伪造完成百分比。
页面首次进入只读取一次；仅当服务器分页可见且索引正在运行时每 2 秒轮询，完成、切换分页、
切换档案或页面销毁后立即停止。手动提交后的 5 秒短暂宽限用于跨过后台任务启动竞态；管理员
登录 Token 在同一凭据会话内复用，避免每次轮询重新登录。状态读取只访问 OpenList/AList
后台内存状态，不读取挂载目录。

Hive 新目录快照保存匿名 `sourceId` 和相对目录路径；旧快照仍可浏览，但没有元数据时不参与
全局搜索。只读枚举不刷新快照访问时间，仍沿用 512 条容量、目录空闲过期和缓存清理规则。
媒体中心全局搜索不发网络请求、不递归扫描服务器，只索引目录、视频、STRM 和音频；按名称完全匹配、
名称前缀、其他名称或完整路径包含、最近缓存时间排序，180 毫秒防抖，最多返回 200 项。

STRM 规则：

- 最多读取 8192 字节；声明长度和流式累计长度都执行上限；
- UTF-8 非法字节以替换字符处理，不允许读取无界正文；
- 取第一条非空、非注释的 HTTP/HTTPS 地址；
- 相对地址基于 WebDAV 根路径解析；
- 最终地址必须与 WebDAV 根严格同源，否则条目无效；
- 任意网络、解析或安全检查失败都只跳过该条目。

目录强制刷新会等待正在进行的同目录请求结束，再发起真实新请求。只有成功结果覆盖
缓存；刷新失败保留最后一次成功数据。目录内容新鲜期与快照空闲保留期相互独立：前者
触发 stale-while-revalidate，后者到期后不再展示旧快照。

## 5. 外部播放器与 MPV

### 5.1 启动参数和认证

播放器参数由 `PlayerConfig.args` 展开。MPV 通过可执行文件名识别并增加 IPC、脚本、
标题、进度和缓存参数。配置中后出现的 MPV 参数覆盖前值，便于策略层在不改用户模板的
前提下追加安全参数。

不能给 MPV 使用全局 `--http-header-fields=Authorization`：实体测试证实它会把 Basic
继续发送给跨来源重定向目标。当前实现只对与播放启动快照中 `serverUrl` 同源的媒体、字幕和外挂音轨 URL
写入百分号编码的 userinfo；空密码保留 `username:` 中的冒号，以兼容 MPV 0.34。
四个实测版本均能完成源站 Basic，并在跨来源重定向后移除凭据。第三方 URL 不注入。

`PlayerConfig.argInjectionAllEnabled`／`AnimeEnabled`／`MovieEnabled`／`SeriesEnabled` 决定固定的附加参数行是否注入，缺省为开启＋三项关闭，即每次播放都注入。其余取值由 `PlaybackMediaInfo` 判定：`AppState.playbackMediaInfo` 在关闭「全部注入」时按来源与逻辑路径查询 `FilmCatalogStore.playbackMediaInfoAt`，读取资源关联作品的 `media_type` 与 `metadata_json.genres`；类型名称命中动画名称集合即动漫，`movie`／`tv` 决定电影与剧集；无元数据、查询失败或关闭「全部注入」时返回 null。查询失败只按无元数据处理并输出英文诊断，不阻断播放。`ExternalPlayerService` 在启动快照中携带四个开关，仅当关闭「全部注入」时通过注入的解析器查询，并以点击条目（`playlistStart` 对应项）的 `catalogPath` 为键；查询与准备阶段并行，构建参数前才等待结果。WebDAV／本地 ISO、BDMV 与光盘菜单由 `BrowserPage` 用同一入口解析后随启动参数下传，音乐会话不参与。分类不命中时 `argsFor` 只保留含 `{url}`／`{subfile}`／`{start}` 的行，避免丢失媒体地址、外挂字幕与单集续播；判定按进程固定，切集、换季与跨作品列表沿用起播结果。使用方式与示例见[外部播放器启动参数分类注入](外部播放器启动参数分类注入.md)。

### 5.2 单集、多集、字幕、外挂字体和音轨

`videoPlaylistMode` 支持 `implicit`／`legacy`，配置缺失默认 `implicit`；没有模式字段的既存播放会话按 `legacy` 恢复。隐式模式由 ExternalPlayerService 持有完整 VideoQueueItem 队列，MPV 维持当前项及其后至多 `implicitPlaylistWindowSize - 1` 项的滚动窗口（默认 2，可设 2～10），使用 `idle=yes`、提前 `loadlist append-play` 和加载成功后的 `playlist-remove` 保持同一进程、窗口及 sessionId；进度与附属资源按稳定条目 ID 和队列代次归属，实际打开前检查来源启用状态，隐式切集保持用户窗口状态。已关联剧集通过 sourceId＋workId 查询现存版本与季缓存，按每集 air_date、季号、集号排序，无日期统一尾排；重复版本占同一逻辑位置。S00 的季归属与自动切季／允许缺季限制统一计算。未整理目录和电影保留目录自然顺序与特典递归规则。起播固定队列，重播按真实路径重建；影视库内关闭隐式会话后，点选最后播放项以外的集数建立独立 sessionId 和队列，保留原会话续播；点选最后播放项或显式续播复用原会话，显式续播以最新会话的待播位置为起点，存活播放器内选集使用原 IPC；版本自动选择，优先沿用上一集的影视根及目录分支；资源准备失败或未触发网络故障策略的 MPV 打开失败时依次尝试其他可用版本，每次切集尝试的版本有限，全部失败保留 pendingVideoIndex；播放器退出按同源待播项保存续播记录，不依据未加载项或上一集的片尾采样判定整个队列完成，成功 file-loaded 才清除 pendingVideoIndex。版本快照可保存可空 rootId，旧快照以路径目录识别同源。VideoEntryPreparer 捕获来源与设置、真实父目录、STRM、字幕、字体及外挂音轨，当前项及其后的窗口项按需准备，控制回调不依赖 BrowserPage 存活；缓存命中的预置条目缺少字幕或字体时，按父目录补查后复用缓存路径，已有缓存字幕、字体和音轨优先，补查失败仍返回可播放的缓存条目。同一准备实例按父目录复用目录与字体结果，负结果只在该实例内缓存。WebDAV 缓存来源的客户端不带来源凭据时，同源外挂字幕由 ExternalPlayerService 在生成播放器脚本前通过已认证客户端取回本次播放代次的本地目录，首集、自动切集、自动切季和恢复会话共用该流程；可直接嵌入凭据的来源保持 MPV 直接加载。应用退出停止自动推进，恢复控制时历史 EOF 只收敛待播目标。

剧集队列的 `episodeNetworkFailureMode` 随 MPV 启动读取，支持 `stop`（停止播放，缺省）和 `autoSkip`（自动切集）。主媒体明确发生终止性传输故障时执行该设置。MPV 上报 EOF 时，还须确认主媒体提前结束。停止播放写入当前代次的故障位置并关闭窗口，应用底部提示一次。续播使用原有退出收尾和 99% 阈值。自动切集使用队列后继，故障集按位置记录。已确认的队列网络故障由该设置处理，其余错误按既有播放器和 OpenList/AList 策略处理。

StreamPath 启动的所有 MPV 会话在参数末尾追加 `--script-opts-append=autoload-disabled=yes`，关闭常见 autoload.lua 的同目录自动 append；该参数已在本项目使用的 MPV 0.34 与 0.41 实测可用。队列映射通过 `change-list script-opts append` 写入原始 JSON（不使用 `%长度%` 前缀，append 会保留 `autoload-disabled` 等其它脚本选项），不再使用会清空整个列表的 `set`。append 预加载的缓存门控只对非本地会话生效：本地文件不依赖播放缓存，直接预备下一项；远程会话仍按原缓存策略。项目最低支持的 MPV 0.34 不存在 `--autocreate-playlist`，因此不追加该选项，避免旧版本启动失败。该防护只修改本次进程的启动参数与队列映射写入方式，不修改队列 JSON 内容、Lua 读取协议、隐式队列逻辑或用户播放器配置，显式多集 M3U 条目保持原样。

传统模式单集使用 `--force-media-title` 设置当前媒体标题。带标题的本地或完整缓存单文件在参数模板使用独立 `{url}` 或缺省播放地址时，经单条目 M3U 将标题写入播放项，沿用单文件的字幕和续播参数。自定义 `{url}` 内嵌参数或 M3U 写入失败时直接传入播放地址。传统多集生成 M3U：

- `#EXTINF` 保存稳定的播放项标题，条目地址为原始播放路径、直链或待实际打开时解析的来源占位地址；
- `--playlist-start` 决定点击的起始集；
- 标题 Lua 为当前文件设置 `media-title`，传统多集优先读取激活播放项的标题；
- 字幕 Lua 监听 `file-loaded`，按 `playlist-pos` 调用 `sub-add`；
- 自动选择关闭时加入轨道但恢复原 sid；自动注入关闭时不增加字幕参数或脚本。

普通视频会话在 MPV 支持 `osd-playlist-entry` 时优先显示 `title`，并向 playlistmanager 传入 `prefer_titles=all`。第三方菜单根据插件自身的实现读取播放项标题。定制插件若直接取文件名，需要在插件侧支持条目标题。

MPV 隐式与传统列表在实际加载时按来源和逻辑路径查询完整视频缓存。运行时以当前加载代次接收查询结果，通过 `stream-open-filename` 打开本地成品或原来源，播放列表条目、标题和顺序保持原样。启用该加载钩子的会话关闭 MPV 自身的下一项媒体预读，隐式窗口仍可预挂条目。缓存媒体的原进度键随播放状态与事件日志写出，字幕、字体和音轨优先使用已有的本地副本。

`videoPlaylistInsertDecimalEpisodes` 默认关闭，仅在已关联剧集的隐式队列中读取缓存 S00 分集标题的小数集标识。以缓存正季集号范围和标题中的明确季标识确定唯一目标季，歧义或范围外维持原首播顺序；同作品其他已缓存季即使没有可播放资源也参与消歧。番外篇按目标正季参与切季范围筛选，再按小数值插入可用正片之间，保留原季集身份、首播日期、版本分组及观看状态。传统列表、电影、未整理目录、光盘和自定义列表不应用此规则；保存后重新起播采用新顺序，存活与恢复的队列快照保持原序。

`implicitPlaylistWindowSize` 位于「设置 → 播放 → 播放行为」，默认 2，可填 2～10，含当前集；贯通统一配置、`PlayerConfig`、设置草稿与启动快照，越界值在读取时夹紧到区间。窗口按「当前逻辑索引 + 上限」向后补齐，`file-loaded` 后先移除窗口外旧项再按顺序补挂尾部；某项准备或挂入失败即停止本轮，下一次加载或接管从缺口重试，不跨过失败项挂入更远集数；窗口内遇到不可用条目停在缺口并沿用原失败链路。传统完整列表、恢复的 version 1 会话与显式多集 M3U 不受影响。

`videoPlaylistSimpleNaming` 默认开启，贯通统一配置、`PlayerConfig`、设置草稿和启动快照。
`BrowserPage` 在当前列表与候选下一季的 `MediaEntry.title` 构建处调用
`AppLocalizations.videoPlaylistTitles`，本地、WebDAV、STRM 和普通视频特典共用该入口。
该入口按片名、年份和季号分组，以已收集的最大集号确定显示位宽，对各集号补前导零；
特别篇与各季分别计算，区间和离散集号分别补齐。各非空字段按片名、年份、季数、集数、
其他信息的顺序用 `·` 连接，字段内部的空格保留。
`VideoFilenameParser` 按明确季集标记、中文季集、日期、动漫集数及年份等证据评分，
低于 70 分或高分候选冲突时返回原名；技术参数不参与集数推断。原始名称、URL、自然排序、
字幕／音轨匹配和历史键继续使用真实文件信息。简中／繁中以中文季数显示，日文／英文采用
各自季集模板；季号 0 统一显示特别篇，片名与原文描述保持原文。新建列表时固定显示名称，
M3U、单集参数及标题／季资源／音轨身份脚本沿用同一条目标题。
隐式队列命中离线缓存时，显示标题仍使用本次队列生成的名称，播放地址和进度身份使用缓存条目。
普通视频的 MPV 列表优先显示标题，状态脚本按运行版本的属性支持情况设置 `osd-playlist-entry=title`，
`playlistmanager` 使用本次会话的 `prefer_titles=all`。第三方列表脚本按各自的标题规则渲染。

普通视频的 `SpecialVideoPlaylistCollector` 复用 `MediaDirectorySource`，按
`scanSpecialChildFolders` 与 `scanSpecialSiblingFolders` 两个独立开关，从当前目录或其
父目录中命中特典词典的直属目录开始扫描，内部允许穿过普通容器目录。前者默认开启，
后者默认关闭；两个开关均关闭时不扫描。扫描同级目录只读取当前目录的父目录一次，
不越过来源根目录；直接进入特典目录时保持该目录为列表起点。配置 `specialPlaylistMode`
为 `off`、`ovaOnly`、`all`，缺失值默认 `ovaOnly`；`ovaOnly` 收取 OVA/OAV/OAD/番外
目录内全部视频及其他特典目录中带对应标记的视频，ONA 只由 `all` 收取。当前目录保留
普通视频及原有 STRM 行为；特典段只收普通视频，按文件名自然正序整体追加，同名用相对
路径排序。扫描验证同源和直属条目、本地最终路径及循环目录，最多深入 5 层、读取 64 个
目录（含同级扫描的父目录）、收取 1000 个视频；WebDAV 同时读取最多 4 个目录，单次
准备窗口 20 秒。读取失败或达到边界时返回完整的已发现条目与不完整标记。ISO、BDMV
与音频沿用独立入口。

关联剧集的隐式队列在 `ovaOnly` 下要求正式 TMDB S00 单集记录。已手动标为 OVA/OAD 的剧集按实际子目录或同级目录匹配，可使用普通目录名称。目录开关、同源同根、目录深度与光盘结构排除仍适用，自动分类沿用特典目录识别规则。

历史的 `playlistRelativePaths` 与播放列表位置同序，底栏续播回到原列表根目录重建列表并
按相对路径定位；媒体中心切集记录使用当前条目的真实父目录，旧历史继续按原字段读取。

普通视频自动切季由 `autoSeasonTransitionEnabled` 和 `allowSeasonGap` 控制，前者默认开启，后者默认关闭。
`SeasonVideoPlaylistCollector` 复用 `MediaDirectorySource` 的直属路径与同源校验，只读取
当前季的父目录及最多 8 个候选同级目录，并在 8 秒内依据候选直属视频文件名确认季号；
每个候选最多检查 64 个视频名称。文件夹中的数字、`Season 02`、`第二季` 等作为辅助
证据，视频文件名中的 `S02`、`S02E01` 等为必要证据；作品名允许续季后缀，季号冲突、
Specials/Season 00、歧义候选和缺失的连续季不触发切换。开启跳季时选择最近的更高季。
候选列表沿用普通视频、STRM、特典、字幕和字体准备流程；不读取普通视频内容。
从列表末项直接起播时先准备候选；从更早集数起播时不阻塞播放器启动，进入末两项后
在后台准备。WebDAV 凭据和来源 ID 从创建浏览页时绑定的服务器取得，避免其他挂载档案
切换后把新季注入到错误来源。
MPV 会话用独立 M3U、逐季资源脚本及 EOF 切换计划，在当前整份列表最后一项自然结束后
调用 `loadlist replace`，保持 PID；`playlist-path` 确认新季实际加载后才更新
`PlaybackHistory` 的列表、底栏和媒体中心。待切换季及进程身份持久化，停止后续播会重新
准备，应用重启后可恢复仍存活的会话；进度继续使用原 `sourceId/profileId`。
普通视频底栏及挂载续播栏提供手动“跳过本季”入口。确认后复用同级候选发现与跳季配置；
运行中的 MPV 仅在下一季 M3U 已准备且 IPC 核对当前 `playlist-path` 后执行
`loadlist replace`，由原列表身份检测提交底栏与媒体中心变更。无活动进程的续播记录
从下一季首项经普通视频入口启动。无候选或准备失败时保留当前列表和续播记录；
ISO、BDMV 与音频栏没有此入口。

普通视频外挂资源按每集所在目录匹配，外挂字体与字幕共用自动注入开关，字体匹配独立于字幕轨道选择。
候选必须同源、同父目录，按字幕专用、常规、字体文件／字体包、备份目录排序。首选目录无可用字体时尝试下一候选。
仅接受候选目录直属 `.ttf`、`.otf`、`.ttc`、`.otc` 文件。视频缓存缺少有效字体时，可用缓存主文件继续播放，并从原来源补查外挂字体。

WebDAV 字体用完整 PROPFIND 清单发现，失败可在后续准备时重试。同一目录按需流式下载，最多 4 个 worker。
单文件最多 64 MiB，每批最多 256 个文件／512 MiB，正常下载准备最长 30 秒。短暂网络错误在同一预算内最多重试一次。
准备状态区分成功、失败、跳过和缓存复用。已取得的字体可以用于播放，结果不完整时界面提示可能使用替代字体。

显式列表先准备点击项，其余目录在短预取预算内准备，剩余条目由有截止时间的 MPV `on_load` 请求按需处理。
隐式队列沿用逐集准备。`sharePlaylistFonts` 开启时，没有可用字体的条目可继承列表根字体。
Lua 在加载时设置对应条目的 file-local `sub-fonts-dir`，旧版 MPV 缺少该选项时按播放器原有字幕行为继续。

`webDavFontCacheEnabled` 开启时，持久目录保存在 `cache/webdav_fonts`。清单按来源、字体目录及文件 URL／大小／ETag／修改时间定位，记录每个有效文件的大小和 SHA-256。
有损坏或缺失时复用有效文件，将修复结果发布到新目录后原子替换清单。不完整清单可提供后续重试的已成功文件。
弱验证标识的字体每 7 天在有机会访问来源时重新获取，失败时仍可使用已验证的完整本地副本。
来源暂时不可用时，可依据同一来源和媒体路径复用此前关联的完整缓存。
活动播放器和续播记录决定保留范围，关闭字体缓存时使用会话临时副本。

同源 WebDAV 字幕只在播放会话无法内嵌来源凭据时取回本地。每个播放代次使用 `cache/webdav_subtitles/<安全会话令牌>/` 独立目录，文件名由 URL 摘要、净化后的原名和原扩展名组成，原字节直接写入，ASS 编码与内容不被改写；同一会话按字幕 URL 复用下载结果，单文件上限 16 MiB、下载超时 20 秒，失败时保留原 URL 交给 MPV。文件先写 `.tmp` 再改名；播放器启动失败、正常退出、终止或会话删除时与该代次其他 MPV 工件一起清理，应用启动后的孤儿目录按活动播放会话清理，活动会话的旧代次保留到会话删除。共享字体开关只在新集没有可用字体目录时补查列表根目录；完整缓存已带字体时不读取目录。

`ExternalAudioMatcher` 对本地、WebDAV、SMB、FTP 和 NFS 的同级目录匹配已支持的音频扩展名。
视频完整主名忽略大小写，接受完全同名或主名后跟点、下划线、空格、连字符、左括号的音轨，
按文件名自然排序并去重。STRM 按自身文件名匹配，目录显示过滤不影响附件候选。
本地通过来源解析并校验根目录边界。WebDAV 使用同源同目录 URL。SMB、FTP 和 NFS 使用
当前挂载的 Range Bridge 地址。结果保存到 `MediaEntry.externalAudioTracks`，匹配阶段只读目录和
必要的本地路径元数据。`externalAudioInjectionEnabled` 默认开启，独立于字幕和字体设置，
随语言、来源及凭据进入播放启动快照。

普通视频的 MPV 链路在每集首次 `playback-restart` 后，由独立 Lua
使用 `mp.command_native_async` 顺序执行 `audio-add(URL, "auto", 文件名)`，同时只打开
一个文件，脚本不写 `aid`。归属核对播放列表、位置和当前文件路径；缺少 `playlist-path`
的 MPV 0.34 用完整列表的路径、标题及条目 ID 确认身份。暂存下一季时先读取旧列表 ID，
避免异步脚本初始化时绑定到已替换的列表。Seek 不重复挂载；切集、换列表或关闭会递增
文件代际并取消当前异步命令，旧回调不继续加载。单项超过 10 秒取消后继续下一项，
加载失败显示简短本地化提示，正常切换取消不提示且不重试。

后续集与下一季只准备候选地址，实际播放后才读取。音轨的网络读取、缓冲和 Seek 由 MPV 处理。
用户显式创建的离线视频包沿用附件清单保存匹配音轨，既有离线包沿用已下载附件。
离线播放同名音轨优先使用本地副本。离线目录快照只提供目录描述，网络音轨须使用当前挂载的有效地址。
音轨脚本和含认证 URL 的列表纳入现有会话产物清理与恢复。媒体服务器、光盘和音乐使用各自的播放链路。

TS/M2TS 使用 `--rebase-start-time=yes`，无历史进度时不得注入 `--start=0`，避免对非零
起始时间戳执行无意义 seek。零点首次起播保持 `cache=no` 快速路径，首次
`playback-restart` 后切入 15～60 秒、最多 128 MiB 的运行态小窗口；非零续播从启动阶段启用
该窗口。拖动时观察到 `seeking=true` 即启用缓存，只有当前文件的新 `playback-restart`、
`seeking=false` 和有效 `time-pos` 同时成立后才启动监控与学习。全程保持
`demuxer-seekable-cache=no`。

同源 WebDAV 普通视频起播复用已准备目录项的正大小及可用的 ETag 和 Last-Modified，缓存策略
无需另发媒体大小探测。STRM 目标、缺少大小的条目和异源地址沿用 HTTP 探测，Basic
凭据只用于同源请求。MPV 打开媒体后，缓存策略用匹配当前代次和路径的媒体快照校验大小，
实际大小变化时重算缓存并丢弃目录验证器。网络字节读取和解复用缓存由 MPV 执行。

### 5.3 会话和进度协议

普通视频的可选启动诊断由 `STREAMPATH_PLAYBACK_TRACE_DIR` 指定独立输出目录，默认关闭。Dart Zone 按播放请求记录准备、优先级、附属资源、缓存策略和进程创建，MPV Lua 记录媒体生命周期及白名单缓存属性；Dart 从播放请求入口、MPV 从诊断脚本加载起各最多采集两分钟。参数中的媒体地址、认证及自定义值不写入诊断，HTTP 大小探测仅记录方法、Range、响应状态与响应头等待。Dart Stopwatch 与 MPV 脚本相对时钟不能直接相减；请求入口、stdout 接收和播放位置推进均是代理指标，没有精确首帧或窗口出现时间。直连 MPV 的完整网络统计需要独立传输观测，不能从 Dart HEAD 探测或 demuxer 包缓存属性推导。诊断日志位于显式目录，不作为会话恢复协议或缓存决策输入。

每次 MPV 启动获得唯一 Windows named pipe。最多两个界面会话，每个会话使用独立的：

- `mpv-current-<session>.txt`；
- `mpv-command-<session>.txt`；
- `mpv-progress-<session>.jsonl`；
- Lua、M3U 和 IPC pipe；
- 缓存策略状态、代际令牌和进程身份。

状态文件前十八行保留缓存与播放采样字段；第 19～26 行为光盘、列表和隐式队列归属：

```text
playlist-pos
path
paused
time-pos
duration
cache-buffering-state
network-speed-bps
cache-idle
speed_src|speed|idle_src|idle_raw
paused-for-cache
bof-cached
eof-cached
resolution
seeking
playback-restart serial
demuxer-cache-duration
forward-cache-bytes
total-cache-bytes
disc-menu-active
edition
edition-list
last-loaded-playlist-path
last-loaded-playlist-position
queue-generation
catalog-path
file-loaded-current
```

MPV 0.41 优先读取 `demuxer-cache-idle`，旧版回退 `cache-idle`；速度优先
`cache-speed`，再回退 `demuxer-cache-state.raw-input-rate` 和旧版 reader 结构。属性缺失
写 `-1`，监控按未知降级，不能抛错或停止播放。

隐式模式的状态及 JSONL 列表位置表示应用逻辑队列位置，MPV 原生列表位置始终为 0。JSONL 同时记录 queue_generation、catalog_path、file_generation 和毫秒 recorded_at；loaded 事件确认实际激活，只有自然 EOF 推进。缓存、进度与轨道回调核对播放代次、真实媒体路径与实际加载标记；准备、等待版本选择及错误闲置期间不写队列完成标记。Lua 时钟通过现有 IPC 与应用校准，人工操作时间边界过滤旧日志与 watch_later。

JSONL 记录每个 `end-file` 的播放列表位置、路径、位置、时长、原因和错误。自然 EOF
删除 SQLite 旧进度，0 秒是明确状态，普通退出允许 watch_later 的精确值覆盖每秒采样。
认证播放 URL 的 watch_later 按实际 URL 的 MD5 读取，最终 SQLite 键和轨道比较均剥离
userinfo。MPV 只有 `reason=error` 才进入 OpenList 恢复判断。

状态脚本同时观察 `paused-for-cache`：起播后的前 5 秒只用于排除瞬时缓冲，之后每段新
缓冲立即追加独立的临时播放点事件。连续健康播放 5 秒、自然完成或到达 99% 时追加清除
事件。退出监听每 2 秒增量落库；临时播放点使用独立 SQLite 表并优先用于下次续播，普通
正式进度即使写成 0 秒也不能覆盖它。

视频和音频启动时都保存 PID、规范化可执行文件绝对路径和 Windows 进程创建时间；MPV
还保存 named pipe。终止前用同一个打开的进程句柄重新核对全部身份和 pipe 服务 PID，
并将句柄持有到终止命令返回后再关闭，使该 PID 在校验与终止之间不能被复用。旧历史缺少
完整身份、查询失败或任一证据不一致时均失败关闭，并保留界面会话供用户重试。
播放历史的读、改、写在单个存储实例内串行执行，并通过临时文件原子替换，避免两个
MPV 会话同时更新时互相覆盖或留下半写入 JSON。

### 5.4 实体版本结果

| 构建                                   | 版本                     | Lua/命令/IPC/进度 | 认证隔离 | 远程 LRC + 封面 |
| ------------------------------------ | ---------------------- | ------------- | ---- | ----------- |
| `mpv-0.34.0-x86_64`                  | 0.34.0                 | 通过            | 通过   | 通过          |
| `mpv-v0.41.0-x86_64-pc-windows-msvc` | 0.41.0-dev-g41f6a6450  | 通过            | 通过   | 通过          |
| `mpv-lazy-20260510-noVS`             | 0.41.0-615-g7b057f66f  | 通过            | 通过   | 通过          |
| `mpv-x86_64-20260610-git-304426c`    | 0.41.0-744-g304426c39  | 通过            | 通过   | 通过          |
| `mpv-v0.41.0-460-g2f6561947`         | v0.41.0-460-g2f6561947 | 通过            | 通过   | 通过          |

四个固定版本来自
`C:\Users\YX\Documents\StreamPathProject\cross_version_testing\打包版本`，第五个版本来自
`D:\MPV_Player\mpv_config-2026.04.14\mpv.exe`。复测命令：

```powershell
$env:STREAMPATH_MPV_TEST_ROOT = 'C:\Users\YX\Documents\StreamPathProject\cross_version_testing\打包版本'
$env:STREAMPATH_PATH_MPV = 'D:\MPV_Player\mpv_config-2026.04.14\mpv.exe'
flutter test --no-pub test/mpv_version_compatibility_test.dart -r expanded
flutter test --no-pub test/external_audio_mpv_integration_test.dart -r expanded
```

测试同时覆盖 Lua、named pipe、四项动态缓存属性、TS、字幕、watch_later、file_error、
idle 完成标记和自然完成后的进程退出。

### 5.5 音频播放链路

音频入口按 `AppConstants.audioExtensions` 识别常见有损、无损、有声书、DSD 与纯音频
容器。浏览页从后台全量目录只收集音频，使用稳定自然顺序创建 `.m3u8`；每个条目的
`EXTINF`、`EXTVLCOPT:force-media-title` 和标题兜底 Lua 均使用服务器文件名，点击项
通过 `--playlist-start` 定位。

伴随资源由 `AudioCompanionMatcher` 在同目录内匹配：

- LRC 必须与音频主文件名完全相同；
- LRC 复用视频字幕设置语义：自动注入关闭时不匹配、不添加 LRC 或 `--sub-auto=no`；
  自动选择关闭时以 `auto` 加入轨道并恢复注入前的 `sid`；
- `AudioLyricsLocalizer` 通过当前 WebDAV 连接读取远程 LRC 原始字节，单文件上限 2 MiB，
  最多四路并发，整批准备上限 10 秒，并把成功读取的歌词写为当前会话专用文件。这样
  MPV 读取的是可 seek 的本地 LRC，不依赖服务器 Range 行为，也不会因远程 LRC 与
  外挂封面并存而阻塞播放列表推进；
- 可选的 `audioDynamicLyricsEnabled` 默认开启。启用时，`AudioLyricsAssRenderer` 读取
  已匹配的本地或会话 LRC，按普通行时间戳、增强 LRC `<...>` 及行内 `[...]` 字词时间戳
  生成会话专用 ASS；相同时间戳的行按原顺序分组，唯一带字词时间的行优先成为主行，
  另外最多两行作为辅助行。每组按实际辅助行数计算歌词块高度并居中，上下文行到歌词块
  边缘等距。`audioLyricsFontFamily`、`audioLyricsOutlineWidth` 与
  `audioLyricsTransparency` 分别控制 ASS 字体、描边宽度与全体文字/描边透明度，默认
  `Arial`、`2.0`、`0%`；设置页描边范围为 `0～8`，透明度范围为 `0～100%`。ASS 使用基础 `\\kf`、`\\move`、`\\fad`，由 MPV 时间轴
  完成高亮、滚动、暂停和 Seek；没有字词时间时只做逐行过渡。转换优先处理起播曲目，
  下载后另有 3 秒转换预算，未转换或解析失败的曲目保留原 LRC。动态模式有歌词时追加
  `--force-window=yes`，使无封面音频也能在 MPV 窗口显示歌词；自动注入与自动选择仍沿用
  原 `sub-add`/`sid` 语义，不影响视频字幕。ASS 与本地化 LRC 同属会话工件并在结束时删除；
- LRC 读取、超限或写入失败时只移除该曲目的歌词引用。会话文件不保存媒体内容、不跨
  会话复用，并在会话清理时删除，因此不属于音频缓存控制或优化系统；
- 外挂封面先选同名图片，再按 `cover`、`folder`、`front`、`album` 等标准名称回退；
- MPV 以 `audio-display=embedded-first` 保持内嵌封面优先；没有内嵌封面时，Lua 以
  `video-add ... yes` 添加并选中外挂图片轨道；
- `file-loaded` 按 `playlist-pos` 注入对应 LRC、外挂封面和曲名。LRC 下载沿用视频链路
  的同源 Basic Auth 与跨来源重定向去认证规则；音频和封面 URL 仍由 MPV 直接读取。

`AudioPlayerService` 与 `ExternalPlayerService` 是并列服务。音频拥有独立进程运行时、
named pipe、状态/命令/JSONL、M3U8、Lua、watch_later、SQLite、历史存储、下边栏集合
和初始化降级路径。二者只共享无媒体类型假设的 URL 安全函数、MPV watch_later 解析器、
`PlaybackMediaEntry` 最小进度契约和已验证的 JSONL 合并器；音频不导入缓存控制、
OpenList 恢复、视频 `MediaEntry` 或字幕匹配模块。

音频状态脚本只写 `playlist-pos`、`path`、`paused`、`time-pos`、`duration` 五行，不读
任何缓存属性。进度仍遵守视频经过实体验证的语义：自然 EOF 删除旧进度，0 秒覆盖旧
正数位置，普通退出允许 watch_later 覆盖每秒事件采样。应用先退出、MPV 后退出时，
继续播放前会先按稳定会话 ID 合并遗留 JSONL 和音频 watch_later，再读取音频 SQLite。
视频与音频共同服从 `resumeEnabled`，关闭时音频不写 watch_later 启动参数或恢复位置。

### 5.6 WebDAV Blu-ray ISO 无驱动 Bridge 链路

WebDAV 原生蓝光菜单通过 helper 内 WinFsp 只读 ISO／BDMV 使用用户配置的兼容 MPV，复用 RangeSource／Metadata Cache／BlockCache。菜单组件通过能力核验后提供入口，用户明确选择菜单，失败时可返回 Title/MPLS 选择，不自动切换或完整下载。Title/MPLS 保持独立链路且不要求 WinFsp 或 Java。

远程菜单复用既有 Range、validator、BlockCache、进程身份和会话清理，历史键保持 `webdavHdmvMenu`。hello 的 `discMenuVersion=1` 协商 `disc-menu`，ready 明确返回 BD-J 检出结果；旧 `hdmv` 请求保留原能力边界。BD-J 仅经完整文件系统传输交给外部 MPV，Bridge 不启动 JVM 或执行 Xlet。程序在 `lib/bdj` 分发固定版本完整 x64 JRE、主／AWT JAR、校验清单及许可证；只向菜单子进程注入 JAVA_HOME、LIBBLURAY_CP 和可写数据目录，不修改系统 PATH／Java。本机实盘验证不代表所有 MPV 构建、商业盘片或真实网盘均兼容。

远程 Java Cache／Persistent 位于会话私有目录并随会话清理，不保存跨会话 Xlet 偏好；本地菜单使用软件数据目录。

菜单使用统一缓存策略：MPV 自动预算 16 MiB，ISO 字节缓存按策略内存预算分配、最高 1 GiB，最多四分之三用于前向预读；JVM／解码器／系统缓存另计。窗口从 8 MiB 起步，连续读取后按消费速度与目标时长逐步扩大，Seek 后重新从短窗口起步；仅菜单保护未消费的前向窗口。短窗口使用 4 MiB 批次；较大稳定窗口的批次取 `max(16 MiB, min(24 MiB, 当前窗口 / 2))`，补充触发量为 16 MiB 与半窗的较小值，独立于传输上限。媒体读取使用单 worker，完整 256 KiB 块到齐即可发布；菜单首批与窗口恢复批次为 4 MiB，Range 不跨 extent。MPV 导航缓存条可能仍为 0。菜单每次从光盘入口启动，不恢复 edition/时间。设置“蓝光菜单进度”默认为独立：不保存菜单线性进度；共享时保存明确 MPLS 的正片进度，退出同步到同源 ISO 的 Title/MPLS watch_later。菜单底栏与媒体中心继续播放依据历史保留光盘和目录，不要求时间进度；不保存光盘 VM 快照。

菜单独立缓存面板（Ctrl+Alt+i）：WinFsp 通过原有每秒 metrics 快照发布最后成功读取位置之后的连续已完成缓存字节，BlockCache 只观察、不请求数据、不改变 LRU。会话 Lua 使用同一连续读取代际内的字节增量与媒体时间增量估算时长；Seek/切集/菜单切换、在途或失败读取、陈旧快照清除旧估算。显示 MiB 与明确标注的估算时长，不写 MPV 原生缓存属性。四语言通过既有本地化目录提供，新会话使用当前应用语言；面板只负责显示缓存信息。

远程菜单会话通过 `iso-menu-events.jsonl` 记录缓冲起止、Seek、restart 和生命周期事件，以及缓存时长、掉帧和最近 Bridge 快照的计数与采样年龄；最多 4,096 条普通事件，达到上限追加截断标记。事件使用 MPV 单调时钟，缓冲状态取属性回调参数；退出归档与既有菜单指标一同保留。标题模式沿用 `iso-performance-events.jsonl` 的事件和汇总。记录不控制暂停、预读或缓存参数；每秒 Bridge 快照不能当成毫秒事件发生时的精确水位。 helper 的可选 `STREAMPATH_DISC_IO_TRACE=1` 在既有 metrics 中附带最多 1024 项的内存事件环，默认关闭，记录 HTTP 阶段、缓存等待、批次和窗口变化；覆盖数量显式输出。事件只含固定类型及数值，不含资源路径或凭据。HTTP 序号只关联同一请求；BDMV 文件内 HTTP 偏移与会话合成缓存地址不能直接比较。

`.iso` 由 `WebDavFile.isIso` 独立识别，不加入 `videoExtensions`、`isPlayable`、
`isMediaPlayable` 或 `MediaLibraryKind`。未启用菜单时，浏览页点击后直接进入 ISO 远程播放系统弹窗，不调用视频或
音频播放函数，也不占用其会话槽位。`IsoPlaybackService` 仅由 `AppState` 可选注册；初始化
失败不影响目录浏览、视频和音频。

`IsoAccessProvider` 是播放器编排与访问方式之间的最小边界。唯一生产实现
`IsoBridgeAccessProvider` 以 pipe 名与 StreamPath PID 启动 x64 helper，核对 pipe 服务 PID，
再通过内存 `open` 消息发送当前 WebDAV URL、来源和凭据快照。helper 与应用命令行、环境变量、
manifest 和日志都不保存这些值。播放仅使用流式读取；manifest v1 仅用于旧活动会话安全收尾。

helper 使用 WinHTTP 手动跟随最多五次重定向，Basic 只发送到 WebDAV 基准同源地址。HEAD 仅
收集提示，权威探测必须由 `GET Range: bytes=0-0` 获得精确 206、Content-Range、长度与一个
字节正文。会话必须具备强 ETag 或 Last-Modified，并以 If-Range 阻止不同版本 ISO 混读。
不支持 Range、长度/验证器不稳定、中途断流或文件变化都明确失败，不重试且不完整下载。

同一 profile 再次打开同一未变化 ISO 时，helper 可读取独立的
`cache/iso_structure/<anonymous_iso_key>.cache`，但每轮仍先执行上述真实 Range/validator 探测。
匿名 key 继续使用 `profileId + 去敏规范 URL` 的 SHA-256；cache 只保存长度、validator 类型与摘要、
固定 schema/libbluray 结构版本，以及 Title/MPLS/章节和多 Clip 时间轴，不保存 URL、原始 validator、
文件名或凭据。所有身份与边界校验通过才跳过完整枚举，且命中路径不构造枚举用 Metadata Cache；
损坏、未来版本、身份变化或 I/O 失败均回到原枚举，且只有新枚举完整成功、ready 已发送后才由后台
任务原子替换，不阻塞后续控制消息或播放启动。该可重建 cache 与 `iso_catalog.json` 用户状态严格分离。

固定 libbluray 1.5.1 安全修订通过 `bd_open_stream()` 读取内存 LRU，枚举、按 MPLS
去重并输出 Title、时长、流大小和章节；AACS/BD+ 明确拒绝。枚举期使用独立 Metadata Cache：
256 KiB demand block、64 MiB 峰值容量且不启动预读。枚举完成先冻结元数据指标，再停止该 Cache，
把最近使用的最多 16 MiB 完整块及跨阶段 refetch 历史以移动语义交给 Playback Cache；不复制字节、
不增加 Bridge 峰值预算。交接块进入普通 LRU，首个 Persistent Context 可复用，正式媒体读取可按
原规则淘汰。Playback Cache 的随机 demand miss 仍使用 256 KiB 小块，顺序预读仍按 4 MiB 配置
单位合并；选择完成后
Flutter 在 `attachPlayer` 前发送一次 `configure_cache`，按所选 Title 最大约 8 秒数据量配置
4～12 个预读块，并把容量设为预读块数加 2、限制为 4～16 块。新播放代际的首个后台批次只取
最多 2 MiB，下一批最多 8 MiB；新代际或非连续窗口重新从短批次开始。
这组启动与恢复批次仅用于 Title 模式。Title 流式媒体稳定批次取 `max(16 MiB, min(32 MiB, 当前窗口 / 2))`，
当前 48 MiB Title 窗口最多合并 24 MiB Range，16／24／32 MiB 短窗口使用 16 MiB 批次。
Title 预读在验证响应头后按完整 256 KiB 块交付；
残块不入缓存，断流仍明确失败，旧代际不得继续发布。WinFsp 菜单同样按完整块交付，
短窗口使用 4 MiB 批次、稳定窗口按 24 MiB 上限与半窗合批，补充触发量按 16 MiB 与半窗取较小值；单 worker、窗口与预算独立约束；旧 remote-disc 适配器仍整批交付。
菜单流式预读的真实 WebDAV 性能与非退化验收尚未完成。
Title 的当前前向消费窗口与调度窗口分离，回收时优先淘汰窗口外块，
没有其他可回收条目时仍允许按 LRU 腾出容量；新播放代际清除旧窗口保护但保留有效完整块。
真实 Seek/切集非退化仍待验收。localhost 只绑定随机
`127.0.0.1` 端口，端点为 `/<128-bit token>/title/<mpls>.m2ts`，支持 HEAD、普通 GET 和
单段 Range。同一 MPLS 的媒体 GET 以独占租约复用一个 Persistent BLURAY Context，使 `bd_seek` 与
`bd_read` 在同一实例上原子执行；Title 切换、初始化失败或读取硬错误才串行销毁并重建，播放
context 同时存活上限为 1。多 Clip、seamless branching、音视频与 PGS 由
`bd_select_playlist()`/`bd_read()` 原样输出。每个连接在 accept 时取得
递增序号；只有更新的 GET 能取得播放代际、shutdown 上一个媒体 socket，并通过异步 WinHTTP
request 的受支持关闭语义取消旧前台与预读请求；迟到完成解析的旧连接不能反向取消新请求。上下文
租约、Title 打开、seek、丢弃偏差、响应头和正文读取均检查代际；context 创建和 seek 前即绑定
generation，被取代的请求直接关闭连接，不返回伪造的 416/503，也不会把 context 交给并发 handler。
loopback 媒体 socket 允许 MPV cache
正常反压，不设发送超时。远端 Range、validator 或读取硬错误会跨
libbluray C 回调边界恢复为明确错误，并以 RST 终止已声明完整长度的 localhost 响应，避免 MPV
把截断流误判为自然 EOF；失败缓存条目只在当前播放代际内保持一致，新代际会重新读取。

HTTP `Content-Range` 与实际 Title 字节保持恒等映射；时间反演重定向因无法保证 EOF 与字节长度
一致而禁用，控制协议请求启用时失败关闭。WinHTTP request 对象持有其父 connection，异步关闭
request 一次并等待 `HANDLE_CLOSING` 后释放。终止失败按
playback generation 隔离，旧请求不能污染新代际。最终 metrics 保留原聚合字段，并以
`metadataNetwork`、`playbackNetwork`、`metadataCache`、`playbackCache` 分开记录枚举与播放阶段；
同时记录 request context 创建、关闭、
存活与峰值，以及远端传输墙钟并集、并发传输墙钟、预读并发峰值、在途字节峰值、批间空窗和
预读命中字节；性能归档记录脱敏的 MPV 终止原因、位置、时长、错误类别、shutdown、helper 哈希、
按 MPLS/目标位置对齐的 Seek 样本、缓存暂停和 Bridge/MPV 总预算。这些字段用于性能观测与验收，
生产路径为单预读 worker 和最多 32 MiB 的单 Range；元数据、DVD 与旧传输路径使用各自既有批次。

本地 M3U8 只含 loopback URI。启动时移除 `{url}`、`{subfile}`、`{start}`、旧 ISO/播放列表、
HTTP header、cookie、referrer、proxy 和原生续播参数；不使用 `--bluray-device`、
`--load-unsafe-playlists` 或 MPV 原生 watch_later。ISO Lua 按 `playlist-pos` 写入章节；非零续播
先等初始 `playback-restart`，只执行一次 `absolute+exact` seek，并在 seek 已实际发出、目标后的新
restart、`seeking=false` 且当前位置距目标不超过 2 秒时恢复播放。`IsoCacheCoordinator` 还要观察到
缓存秒数增长或位置实际推进后才开始采样，并复用现有策略与本地学习核心，以真实
WebDAV ISO URL 和 Title 码率拆分 Bridge/MPV 总预算；ISO MPV 使用独立 IPC，常规前向上限为
512 MiB。MPV 对 localhost 测得的速度不进入学习，吞吐由 Bridge 的远端实际
传输字节/有效传输时间提供。服务关闭磁盘缓存、全量 cache 等待及跨 Title 预取，并强制
`idle=no` 与 `keep-open=no`，因此播放列表自然完成后 MPV 和等待
其进程句柄的 helper 会正常退出，不残留 ISO 单任务占用。MPV/helper 命令行、manifest、catalog
和 metrics 均不含远端 URL、凭据、远端 Token 或签名参数；M3U8 只包含一次性 localhost token。

Title 状态文件在缓存时长之后记录 MPV 的前向字节与总字节，未知值为 `-1`，旧文件保持可读。
构建参数 `SP_UHD_FORWARD_CACHE_DISC_KEY` 可以为一个经验证的匿名 ISO 键开启 640 MiB 试点，
默认关闭。试点要求实际命中远程高码率蓝光 Single，现有计划以 512 MiB 起播。稳定播放后以
连续前向水位及 Bridge 远端字节差分判断供数余量，核对有效后向上限、系统内存与共享预算。
前向配额经 MPV 读回确认后同步给压力监控。容量调整和普通压力调节串行写入，MPV 继续按自身配置
保留后向额度和借用。试点决定归档在 Title 性能事件 JSONL 中。

ISO Title 顺序、选择结果和最后 MPLS 只写入 `iso_catalog.json`；各 MPLS 的时间点只写入
`iso_watch_later/<匿名 ISO 键>/`。匿名键由稳定档案 ID 和去掉 userinfo、query、fragment 的
规范地址摘要生成，持久化数据不保存远端地址。退出时由 ISO 专用 JSONL 同步 watch_later，
自然完成会删除该 MPLS 的旧续播点。该状态不进入视频/音频 SQLite；媒体中心 ISO 分栏只读
取这套独立状态，`media_library.json` 与共用视频底栏历史仅保存 ISO 资产和会话引用。
`iso_structure/` 只保存可重建结构，普通缓存清理会删除；活动 ISO 仍由双进程身份和唯一收尾任务
保护，清理不得与 helper 读写并发。缓存命中判定只在 helper 启动枚举阶段执行，不进入播放或 Seek
热路径。

ISO 同时只允许一个准备或播放任务。manifest v2 依次写 `bridge-starting`、`launching`、
`playing`，保存 transport 与 MPV/helper 各自的 PID、规范 exe 路径和 Windows 创建时间，
不保存端口或 token。helper 在绑定前依赖控制 pipe，绑定后持有 MPV 句柄，因此 StreamPath
退出后 MPV 继续播放。应用重启同时核验两者，任一身份缺失或探活未知都保留目录并阻止普通
缓存清理；两者明确退出后才同步进度和删除小型会话目录。
数据库维护和学习数据清理不依赖 ISO 模块。

WebDAV 远程 ISO 支持 Windows x64 未加密 Blu-ray ISO 的原有 Title/MPLS 和可选 WinFsp 原生 HDMV／BD-J 菜单；不实现 AACS／BD+ 解密。DVD ISO 的标题播放见 5.8；完整媒体离线缓存独立于流式 BlockCache。本地 ISO/BDMV 的 `bd://menu`
能力由配置的 MPV 提供，完整菜单交互仍需在目标环境验收。界面覆盖四语言。
自动化与本机受控测试不能替代真实网络和光盘验收。真实未加密 WebDAV Blu-ray ISO 的
固定五轮前后基线、多 Clip、自动切 Title、音轨、
PGS、跨进程生命周期、Structure Cache Warm 收益、固定 Seek 非退化和读取量完整验收仍待完成。

### 5.7 ISO/BDMV 外挂字幕

蓝光外挂字幕由 `IsoSubtitleContext` 共用 `MediaDirectorySource` 发现资源，支持本地/WebDAV 的 ISO 与 BDMV
文件夹；只在「自动注入匹配的外挂字幕、外挂字体与 LRC」开启时发现和挂载，候选仅接受 `.ass`、`.ssa`、
`.srt`。持久绑定位于 `library/iso_subtitles/<匿名光盘键>.json`，不进入普通视频字幕或进度状态；
`IsoSubtitleMatcher` 综合时长、集数、名称、语言和格式选择最高分候选，明确 MPLS 优先于推测，用户绑定
与禁用优先，来源及光盘路径隔离绑定。命名、目录位置与手动绑定方式见
[ISO与BDMV外挂字幕命名与使用](ISO与BDMV外挂字幕命名与使用.md)。

ISO 使用文件大小/修改时间，WebDAV BDMV 使用结构 revision，本地 BDMV 使用 `BDMV/index.bdmv` 的大小/
修改时间约束复用；revision 变化或缺少可靠版本时保留绑定文件并提示重新确认，活动会话按自己的
revision 恢复。目录发现复用当前完整目录缓存：ISO 搜索其父目录，BDMV 搜索光盘根目录及盘名限定的
父目录文件，字幕子目录只读取一层；缓存元数据不能等同于远端内容强校验。

WebDAV 原始字幕字节写入光盘会话目录，本地字幕直接引用经过来源解析的路径；字幕最多 64 个、单文件
16 MiB、会话副本总量 64 MiB，字幕/字体共享 10 秒准备预算，目录发现另有 10 秒预算。字体复用既有局部
字体目录与下载器，仅候选含 ASS/SSA 时准备。本地会话副本位于 `cache/local_iso_subtitles`，通用清缓存
保留该目录；播放退出和后续浏览/启动检查只回收进程身份明确失效的会话。

Lua 使用最终 Title 顺序或 MPV 明确 MPLS 标签识别节目，身份与时长确认后加载字幕；普通 Seek 不重复
加载，菜单字幕加载不执行 Seek、不修改 `sub-delay`，保留用户的菜单章节落点和播放位置。MPV 原生菜单
切换后的外挂字幕存在时间轴兼容限制，可能与画面不同步。时长同时用于字幕匹配评分及核对播放器已
识别身份，轨道归属同时核对字幕类型、ID、路径和会话标记。运行中映射更新核对
session/generation/MPLS 并等待 Lua 回执。该链路不依赖菜单进度共享，不修改 native、Range、WinFsp 或
用户 MPV 配置。

### 5.8 DVD ISO 标题播放列表

本地与现有网络适配器的未加密 DVD-Video ISO 由同一 ISO Bridge 提供标题播放列表；ISO 准备阶段识别盘种，DVD 不提供蓝光菜单入口。普通 MPV 仅解复用和解码 MPEG-PS，支持不带原生 DVD 功能的构建；不需要 WinFsp、专用 MPV、DVD 菜单或音视频转码。DVD 不加入普通视频扩展名或进度数据库。

固定 `libdvdread 7.1.1`／`libdvdnav 7.0.0` 从本地校验源码归档以 MSVC C11 构建，许可证、归档与构建补丁随包提供。源读取复用 LocalIsoSource／RangeSource、Metadata Cache、BlockCache、If-Range、播放代次和双进程生命周期。标题从复位 VM 寄存器进入，libdvdnav 执行 pre／Cell／post 命令和确定性跨 PGC 跳转；进入菜单或其他标题即结束当前标题路径。普通 Cell 直接构造固定扇区映射，交错 Cell 按 NAV／DSI 与 libdvdnav 的第一角度 VOBU／ILVU 算法建立固定索引；索引完成后 HTTP 请求只读取不可变映射，不共享顺序导航状态。交错索引使用独立 2 KiB BlockCache 按需读取 NAV，不遍历音视频扇区；普通标题无需初始化扫描 NAV，远程交错标题的初始化成本随选定路径的 NAV 数量增长，长标题在高延迟来源上的首帧等待仍需评估。SCR／PTS／DTS 以 90 kHz 时基和逻辑 Cell 累计时间规范化，随机 Range 的输出字节保持一致，映射查找采用二分。相同物理 Cell 的不同逻辑位置具有各自时间轴，章节只包含实际经过的路径。随机／计时／计数器命令、循环、Cell 中途恢复及静止等待明确报告不支持；无限等待和交互按钮要求独立菜单会话。CSS 加密不解密。不可线性播放的标题在列表中明确提示并跳过，其余标题仍可选择；整盘没有可用标题时结束准备。DVD 位图字幕包随 MPEG-PS 保留，IFO 调色板未单独注入，字幕颜色需要单独验证。

结果包含 `discType`，标题使用 `programmeId`；Blu-ray 五位 MPLS 与旧 manifest／catalog／字幕绑定可继续读取，DVD 使用 `dvd-title-01`～`dvd-title-99`，内部续播身份为 `dvd-title://01` 等，不用于 MPV 启动。目录选择、排序、逐标题续播和影视库状态导入／导出复用原有独立 ISO 状态；本地 DVD 使用 `legacyTitle`，本地 Blu-ray 沿用 `localHdmvMenu`，进度读取按播放模式选择对应服务。

DVD 可重建结构缓存以固定解析器版本、长度和资源版本摘要验证最多 32 个 256 KiB 元数据块，并校验整体 SHA-256；暖缓存仍执行实际 Range 版本探测，损坏或失配时冷解析。Blu-ray 结构缓存格式保持兼容。完整离线缓存命中时从索引的本地 ISO 读取，保留原网络来源及进度身份；本地读取不参与网络吞吐学习。

外挂字幕和字体复用 5.7 的发现、预算、开关、手动绑定和会话脚本，DVD 明确标题命名使用 `片名.TITLE01.chs.ass`；单 ISO 目录允许省略盘名前缀。DVD 绑定使用 version 2，原 version 1 Blu-ray 绑定继续兼容。MPV 0.34 沿用既有字体边界：缺少 `sub-fonts-dir` 时不注入字体目录，但字幕和标题播放仍可用；具备该能力的构建使用独立会话字体目录。

### 5.9 MPV 本地配置与资源管理

「设置 → 播放设置 → 播放器 → 管理 MPV 配置」以进入时已保存的 `PlayerConfig` 发现本机播放器和配置文件，同时读取设置草稿里的参数模板及方案选择供预览。实现集中于 `lib/features/mpv_manager/`。页面持有扫描、文件监听和参数探测的生命周期。

顶部导航使用页面可用宽度。「MPV 参数」沿用待整理页的固定工具栏与内部滚动，宽窗在左侧定位文件和 Profile 块，窄窗将定位控件移到编辑区上方。支持复制配置路径、搜索和分类筛选。表单、源码和双向对照共用编辑区，分栏随可用宽高和文字缩放排列。「配置方案」同步展示方案列表及详情，窄窗以方案选择器进入详情。

参数目录按已配置、可用参数与已修改浏览，支持原名、四语言名称、用途与别名搜索。跨文件检索从扫描结果和已有草稿读取声明，按文件、物理块和源行定位。离线说明适用于收录的重点项，类型、范围、候选值与参考默认值取自当前 MPV。对未提供详情的选项保留名称与精确文本输入，参数只有在明确添加至文件和作用域后才进入草稿。

Profile 管理按名称展示物理块与已知引用，支持新增、复制、重命名、删除及原文对比。修改预览显示可能影响的声明与引用，具体改动只提交到选中块所属文件的草稿。`[default]` 表示恢复全局配置，条件表达式只作文本处理。打开其他配置目录用于浏览或编辑所选文件，改变实际播放来源由播放器设置负责。

配置条目采用紧凑自适应排列：宽窗中名称、值、菜单路径及操作同排，类型与默认值通过名称区域 Tooltip 提供；窄窗或文字放大时显示独立标签并换行。`input.conf` 的 `#menu:`／`#!` 注释作为独立字节区间保存，纯菜单命令及分隔项保持前导 `#`；菜单修改只替换对应区间。快捷键按菜单首层分类，无菜单标注的命令按作用分类，搜索包括菜单路径。

新增快捷键和改键使用同一录入逻辑，写入草稿前检查当前文件同一区段的启用绑定。冲突提示可定位现有绑定或继续保留同键声明。常用命令模板按实际探测到的命令筛选，可调整数值并预览生成的命令，原始命令可直接录入。

快捷键列表、菜单树与源码编辑同一份 `input.conf` 草稿，可按原始行相互定位。菜单树按静态菜单路径分组，区分绑定、菜单专用命令及分隔项。空分组保存在当前编辑页。重命名和更改层级使用路径字节区间，排序按原文件的菜单声明位置交换行内容并保留各位置的换行符。排序与批量操作预览一次差异，确认后以一个草稿撤销步骤应用。命令模板只对可以逐字往返的命令回填控件。

子页正文复用 `StreamPathSectionSwitcher` 的 220ms、30px 水平分段淡出淡入，按页签顺序决定方向；顶部导航保持独立。请求页签与已激活正文分别持有，切换结束后激活最终目标并读取源文件，旧正文在运动期间稳定，冷正文等待时留空。减少动画设置沿用共享组件；切页保留各文件的会话草稿。菜单路径到后续未被引号包围的 `#` 为止，尾部状态标注等内容保留在原字节区间外。

脚本配置关联只接受静态 `read_options` 参数对应的真实文件，词法扫描跳过注释与字符串示例；动态参数保留手动关联入口。配置来源记录文件存在状态，缺失的显式引用及默认创建位置在界面标明；空路径和目录不作为配置文件，着色器资源清单只列真实文件，失效引用仍可在参数原文中管理。

「本地插件」宽窗采用独立筛选列表和详情编辑区，窄窗顺序排列。显式脚本加载依据保留声明文件、原行或启动参数，自动加载状态与文件是否停用分别展示。自动加载脚本以 `.disable` 改名，改名前确认目标、检查受影响文件草稿和显式引用。关联配置共用各真实文件的草稿。仅已核验完整源码指纹使用对应类型控件。

「着色器」分别展示资源和选中物理块中的引用。链内插入、排序与移除沿用 MPV 路径列表转义，以文件草稿提交。独立 `glsl-shader` 和 `glsl-shaders-append` 保留单路径语义。引用详情显示作用域、行号、解析路径及缺失状态。

Windows 导入使用类型筛选的 `IFileOpenDialog` 和导入区域内的 OLE 拖放，进入同一预览和复制流程。资源复制在后台 isolate 执行，按项在配置根目录下暂存完整文件或目录，再通过拒绝覆盖的原生移动发布。预览列出源文件、目标、链接限制、重名和可单独确认的脚本选项文件。脚本默认发布为停用状态，目录脚本保留资源结构，着色器目录保留 GLSL 相对路径。导入不执行脚本或编译着色器。着色器链修改由用户另行保存。

`discoverMpv` 解析绝对路径、PATH 和 `mpv.com` 对应的 exe，复用 `PlayerConfig.argsFor` 的媒体分类契约。按 `--config-dir`、`MPV_HOME`、`portable_config` 与 Windows 常规配置位置识别候选来源，处理 `--no-config`、`input-conf` 和本地 include；保留每个源文件的边界。界面可选择分类上下文和浏览其他目录；浏览不修改启动参数。条件 profile 和自定义加载器不执行求值，不能从文件视图断言任意时刻的最终选项值。

`MpvCapabilityProbe` 创建独立隐藏 MPV 进程，固定 `--no-config`、`--load-scripts=no`、无音视频输出和私有 IPC，读取版本、可用名称、重点项详情、命令与按键后退出。其他详情在选中时按需读取。可用名称中允许出现没有独立详情的别名，未知能力保留文本编辑。页面退出会回收探测进程，播放会话与配置管理器各自独立。

`MpvSchemeSettings` 通过 `SettingsConfigDraft` 随 `StreamPathConfig` 保存，方案定义由稳定 ID、名称、真实配置目录和可选启动 Profile 组成。方案定义可以共用目录，移除定义时只移除其播放映射。媒体类型分为电影、剧集、动漫电影和动漫剧集，开启自动匹配后优先匹配分类，未指定或缺少分类时使用手动默认，最后使用原播放器设置。

`previewMpvLaunch` 与正式 MPV 视频、ISO 标题和光盘菜单共用方案解析。解析先执行 `PlayerConfig.argsFor` 的模板分类筛选，再为命中方案生成独立的配置目录、启动 Profile 参数。显式生成的目录与 Profile 按字面值传递，其余参数继续经过各播放入口的模板展开和过滤。禁用配置读取或无法拆分的冲突须在保存方案选择前处理。未命中方案时使用原播放器模板，音乐与其他播放器沿用各自的启动规则。

正式播放读取已保存的播放器设置快照。分类注入和自动方案共用影视库查询，视频使用实际起播项的来源与逻辑路径，包括 STRM 和已缓存资源。每次起播匹配一次，进程内切集沿用同一方案。同一应用进程内自动恢复复用已解析的方案。仅为自动方案查询的分类不参与 ISO 主标题判断。

单项启动按实际起播条目展开模板，媒体地址及字幕路径按原文传递。非 MPV 播放器从历史恢复时使用对应的媒体和字幕。

静态诊断在后台 isolate 读取选中方案及其本地引用，合并对应的文件草稿。结果包含严重程度、原路径和解析路径，按文件快照、物理 Profile 块与源行定位。定位前核对当前快照。检查使用已获得的参数类型与范围元数据，预览覆盖和条件或脚本运行结果分别呈现。诊断读取不执行 Lua、JavaScript 或 GLSL。

单项验证通过 `MpvParameterValidation` 将白名单中的布尔、数值与枚举参数交给独立 MPV 解析。使用无配置、无脚本及空音视频输出的固定参数，分别报告接受、拒绝和无法验证。验证只检查命令行值的解析结果。

`MpvTrialPlan` 预览选中方案的本地引用及草稿。已保存模式读取实际配置目录。草稿模式在该次试播目录组织配置和资源，根据物理文件关联覆盖冻结的草稿。受支持的绝对目录内引用仅在临时副本中重定向。外部引用沿用原路径，无法纳入的外部草稿、链接或会冲突的进程选项在预览中指明。

`MpvTrialSession` 通过 Windows 本地视频选择器和独立 MPV 窗口播放。使用经过 PID 校验的私有 IPC，关闭续播读取与退出保存，手动写入的续播数据位于本次临时目录。进程退出后释放 IPC 及临时资源。会话状态与限量日志由配置管理器持有，日志脱敏并在有准确位置信息时链接到源行。第三方脚本与条件 Profile 按所选配置执行。

`MpvDocumentSnapshot` 保存 UTF-8 原始字节和语法节点区间，分别解析 mpv.conf、input.conf 和标准 `mp.options` 脚本配置。`MpvTextEdit` 使用字节起止位置、预期原文和替换内容提交，未编辑区域逐字节保留；BOM、原有混合换行、末尾换行、引号、注释、重复项、profile 块和定长 UTF-8 字节值均随原文保留。无法解析的行由源码视图处理；非法 UTF-8 不自动转码。脚本配置中的行内 `#` 和引号按其字面值保留，不套用 mpv.conf 规则。

管理器按真实文件目标持有 `MpvFileDraft`，记录磁盘基线、当前字节和会话撤销历史。参数页的表单和源码共用草稿，按物理块和源行双向定位。其他页签的源码窗口可将本次文本应用到相应草稿。显式保存一个文件时，按原磁盘基线合并提交该文件的差异。返回设置或真正退出程序时，可以保存、放弃或取消；关闭到托盘保留编辑页和草稿。

`MpvFileStore` 在后台 isolate 串行提交，核对文件快照后写入同目录临时文件并 flush，既有文件通过 `ReplaceFileW` 替换，新文件通过无覆盖的 `MoveFileExW` 发布。链接路径定位到真实目标，保留链接。外部修改、权限和占用失败均明确反馈；不进行截断重写。替换前原件和操作记录提供恢复依据，未完成的归档记录在能够核对磁盘状态时仍可恢复；外部程序之间不承诺强事务隔离。

历史与手动脚本配置关联存放于 StreamPath 配置目录下的 `mpv_manager_history/`，供管理器读取。每个源文件保留最近 50 次历史修改。恢复先核对真实文件路径、存在状态和修改后内容，再生成一条新的恢复记录。若未完成的替换仍有原件备份，则按该记录核对留下的磁盘状态。

脚本清单支持单文件 Lua／JS、目录脚本和显式加载引用。自动加载脚本使用 `.disable` 后缀启停；存在显式引用时通过其配置或启动参数管理，避免重命名后产生失效引用。标准 `read_options` 标识与默认脚本名用于关联配置，用户可手动关联。uosc、thumbfast 和官方 autoload 的部分常用参数仅在完整源码指纹匹配已核验内容时启用专用类型控件；其他版本与未知脚本保留通用键值和源码编辑。

着色器列表来自已知着色器目录和配置引用。启停修改所选声明，保留文件原名；`glsl-shaders` 列表内可调整顺序或移除单个引用，保留转义分隔符。单项 `glsl-shader` 与 `-append` 仍按单条路径处理，不把跨文件、跨 profile 的声明归并成新的列表。源码编辑不执行 Lua／JS，也不编译 GLSL。

### 5.10 MPV 窗口嵌入

`videoWindowMode` 为 `external`／`embedded`，旧配置及缺失字段使用 `external`。配置转换、设置草稿和播放启动快照保留该值。普通视频、STRM、本地光盘标题以及 Bridge 的 ISO／BDMV／DVD 标题可使用 Windows 原生子窗口容器；音频和光盘菜单保持独立窗口。能力检查在开启模式或更换播放器时运行独立的无配置、无自动脚本探针，以可执行文件路径、大小及修改时间绑定成功记录；准备播放时复核文件属性，尚未验证或检查失败时使用外部启动路径。

`MpvWindowCoordinator` 只持有窗口生命周期，媒体服务继续管理队列、字幕字体、外挂音轨、认证、缓存和进度。原生容器位于 Flutter 内容窗口之上，MPV 通过 `--wid` 建立子窗口；原生层核对 PID／创建时间与 DPI 上下文、恢复子窗口输入并同步客户区。命令复用已有 IPC，专用事件连接在后台持续读取属性；控制命令核对进程身份及 named pipe 服务端。全屏由 StreamPath 执行并与 MPV 的 `fullscreen` 双向同步；原生层使 MPV 子窗口的最大化／最小化样式跟随宿主，MPV 原有按钮与窗口菜单均可请求最小化、最大化和还原，全屏状态与普通最大化分别处理。启动窗口、IPC 与初始属性读取共用 2 分钟预算，管道归属直接核对已连接句柄；短请求超时允许在预算内重连。持续属性连接中断后恢复订阅，只有确认进程退出才结束播放页；转换未确认时保留容器和会话。嵌入切集不重复强制全屏；转为独立窗口后恢复原状态脚本的窗口行为。

内嵌会话通过独立 Lua OSD 菜单提供全屏、最大化／还原、最小化、转独立窗口和结束播放；默认 `Ctrl+Alt+M`，冲突时保留用户绑定；设置页可配置呼出、上、下、确认及关闭五个快捷键，保存后对新会话生效，首次编辑前兼容 `streampath-window-menu-key` script-opt。菜单脚本写入会话缓存并由当前会话 IPC 加载，不依赖第三方插件；菜单操作键为默认值且检测到 uosc 时使用公开消息打开独立菜单并通过菜单状态确认，自定义菜单操作键时使用内置菜单，无法确认时关闭该菜单并使用内置 OSD，已打开的 uosc 菜单保持。窗口系统菜单提供全屏、转独立窗口和结束播放备用项，窗口模式可右键宿主上边缘呼出。Lua 动作经持续 IPC client-message 到独立串行操作队列，验证会话 pipe、递增序号及进程归属，转独立窗口和结束播放复用协调器。菜单文案跟随应用四语言设置。窗口关闭、脱嵌及错误恢复继续使用原有生命周期。

应用模态路由遮挡时隐藏原生区域，返回后恢复。容器在布局尺寸确认后显示，DPI 或窗口指标变化时重新提交物理区域。正常退出先设置 `wid=-1`，确认同一进程建立独立顶层窗口，才释放容器并继续应用收尾；转换可引起视频输出重建和当前位置重新定位。转换失败保留播放器和父窗口，不盲目重启或终止进程。结束会话时先让宿主播放页让出并完成返回页面绘制，恢复播放前的全屏状态后再销毁原生容器，避免窗口内容区露出未重绘区域；等待只在实际挂载宿主导航时进行，单次有上限。应用被强制终止后的播放器存活不属于该模式保证范围。

用户 MPV 配置目录、input.conf、脚本、着色器、VO、硬解和 GPU 参数继续沿用已有启动规则，功能不改写用户文件。窗口几何、置顶、独占呈现及插件的独立窗口操作受嵌入模式约束；真实插件组合、HDR／VRR、多 DPI、多显示器及光盘标题的实体音画需要分别验收。

## 6. 缓存控制系统

### 6.1 视频离线缓存

`AppState` 唯一持有 `VideoCacheService`，范围由 `FilmCatalogPlaylists.cacheResourceGroups`
复用播放列表逻辑分组，并接纳 ISO／BDMV。`VideoCachePlanner` 收集所选版本、现有匹配规则
选中的字幕、字体、音轨和光盘完整清单；WebDAV 自身目录条目不参与文件选择。
确认窗口复用 `SPDialog` 和共享滚动、菜单、文件夹选择器，文案覆盖四语言。
开启自动缓存外挂文件时，`VideoCachePlanner` 在视频入队后按字幕、字体和音轨开关发现附件，
复用播放侧的匹配规则和缓存文件传输。后台附件沿用视频任务的来源身份、缓存目录和原始相对路径，
随所属任务暂停、继续或删除。下载状态和容量以主任务清单为准，离线播放按已完成的附件提供本地文件。

下载 worker 持有独立 `library/video_cache.db` 索引；`config/video_cache.json` 保存默认目录和自动附件选项，
缺省为数据目录下的 `video_cache/`。同一索引保留各批原目标位置，修改默认值不迁移旧文件。
ISO／BDMV 在实际起播前按来源身份与逻辑路径重新查询完整缓存，命中时通过 `localPath`
接入原有 Bridge Title／菜单流程；未命中时从真实挂载来源读取，使用其凭据与存储桥地址。
缓存查询默认不显示通知，仅实际起播遇到失效成品时提示在线播放回退；缓存光盘窗口明确显示本地读取。
清单只保存来源账号摘要、逻辑路径、资源版本、目录展示快照、持久进度身份与文件检查点，
网络凭据和临时传输 URL 仅在内存解析。普通清理保护已登记下载所在目录，库导出只打包原有
逻辑资料和图片，不打包视频。

SMB、NFS 和 FTP 来源的 STRM 以来源 ID 和 STRM 条目的逻辑路径保存播放进度。在线播放和本地缓存共用该进度键。在线读取时，若逻辑键下没有进度，则读取旧版按解析地址保存的进度。

worker 最多并行两个文件，顺序流式写盘，约两秒刷盘提交检查点、最多每 250 ms 推送进度。
HTTP 实测 Range 并核对 `206`、精确范围、长度及强 ETag 或合格 Last-Modified，关闭透明
解压；恢复先重新解析链接并验证身份。SMB／NFS 使用独立句柄连续读取，FTP 使用 libcurl
持续传输、64 位 REST 偏移及有限缓冲。任务空间按实际卷合并预留，并保留 256 MiB；
Windows 通过 `GetDiskFreeSpaceExW` 查询用户可用空间，FAT32 单文件限制在入队前检查。
临时网络错误按 1、2、4、8、16、30 秒重试；错误范围、版本变化和不具备安全续传条件会停止。
成品按 `.partial` 写入、校验后同目录改名，索引的 finalizing 状态用于恢复改名与提交之间的中断。

`CachedPlaybackTarget` 分离本地物理路径与原观看身份。缓存查询先于来源挂载、目录读取及播放
准备；完整视频及必要附件才可命中，BDMV 要求整盘完成。`VideoCacheSource` 提供离线目录和附件，
默认返回已保存快照；显式强制刷新优先请求原来源，来源不可用时回退已有快照，未缓存目标按需回到原来源。
完整缓存命中时普通视频不重新读取父目录，只有缺字幕或字体时才按目录补查；补查失败不改变缓存视频的可用性。
普通播放复用 `VideoEntryPreparer`、MPV 队列与进度同步；ISO Bridge
使用本地读取源并保留原 Title／MPLS／菜单及进度键。在线播放准备等待下载暂停，结束后只恢复
自动暂停任务；退出等待 worker 完成取消、刷盘及索引提交后再释放来源。

应用公共外壳中的下载按钮和非模态面板独立监听缓存快照，进度不触发整个 AppState 重建。
有排队、下载、暂停或失败任务时保留入口；管理页负责成品与未完成项目，删除时检查播放占用和
附件引用。

缓存控制是增强层，任何配置损坏、探测超时、内存读取失败、智能建议器异常或 IPC 失败
都只能跳过或降级，不能阻塞起播。

本节的策略与学习核心适用于普通视频、STRM 和 ISO。普通视频与 TS/M2TS 由
`CachePolicyService` 和 `PlaybackMonitor` 执行；ISO 由互斥的 `IsoCacheCoordinator`
协调 Bridge 与 MPV，但复用同一份匿名学习数据。同一播放会话只能由一个执行控制器写入
缓存参数。音频禁止进入媒体探测、缓存策略、动态监控和缓存 IPC 更新；音频启动还会移除
用户播放器模板中的 MPV 缓存参数族，确保完全回到 MPV 默认缓存。该边界由源码依赖检查、
参数过滤单元测试和启动集成测试共同覆盖。

### 6.2 确定性策略

核心输入包括媒体长度、已知时长/码率、分辨率、可用内存、活动会话数、用户模式和
历史元数据。计算顺序：

1. 内存预算 = 可用内存乘安全比例，并受配置上下限约束；
2. 多会话按活动数和压力折减单会话预算；
3. 优先使用可信元数据码率，其次用 `文件大小 × 8 ÷ 时长`，最后按分辨率估算；
4. 目标字节约为 `码率 × cacheSecs × 125000 × 1.3` 并受预算封顶；
5. 码率未知时不伪造可达秒数，直接使用预算作为字节上限；
6. 小文件可进入全量缓存候选，但全缓存真值只取 `bof-cached && eof-cached`；
7. TS/M2TS 保持 `demuxer-seekable-cache=no`：零点首次起播先使用 `cache=no`，首次
   `playback-restart` 后切入 15～60 秒、最多 128 MiB 的小窗口；非零续播从启动阶段启用
   该窗口，不注入 `--start=0`。

媒体探测使用 HEAD；服务器不支持或没有长度时回退 `Range: bytes=0-0`。总 deadline
默认 1.5 秒，最多 5 次手动重定向；Authorization 只在同源保留。ETag 和
Last-Modified 用于元数据失效判断。

### 6.3 播放中监控

监控默认每 5 秒读取状态文件并维护 O(1) 聚合量：

- 卡顿真值优先使用 `paused-for-cache`；旧版缺失时回退 `0 < buffering < 100`；
- 已暂停、播放结束或全缓存时跳过网络不足判定；`cache-idle=true` 只有在前向水位未知的旧版
  降级路径、已到 EOF，或前向缓存达到 `min(当前 cache-secs, 30 秒)` 时才视为安全；
- `cache-idle=true` 且前向水位连续不足时，在原策略预算和动态上限内同步扩大缓存秒数与字节上限，
  不把本地读取线程停滞直接误报成上游带宽不足；
- 已知码率按相对阈值判断；未知码率使用 512 KB/s 和 256 KB/s 绝对阈值；
- 连续卡顿可直接增档和告警，不依赖可能是缓存读取速度的瞬时值；
- 内存压力连续出现时降档，健康样本连续出现后逐步回落到基线；
- 普通 MPV 状态协议提供 `seeking`、当前文件内递增的 `playback-restart` 序号、
  `demuxer-cache-duration`、`fw-bytes` 和 `total-bytes`；TS/M2TS 只有在当前文件完成定位并再次
  开始播放后才进入稳定采样；
- 普通网络媒体在首次打开和 seek 后建立 10 秒媒体缓冲；TS/M2TS 零点快速路径仍关闭缓存，
  运行态启用后使用 5 秒恢复水位；
- 切集使用文件代际和状态序号，迟到的旧探测不能覆盖当前曲目；
- IPC 更新失败不影响播放，且不重启 MPV。
- TS 监控需要同一 generation／restart 序号的连续健康位置推进，并等待 IPC 成功后复核当前状态；Seek 会撤销监控就绪状态，时长回写沿用已就绪序号。缓存开关按已确认值抑制重复写入，容量与寻址选项先于 cache 开启应用；前向目标是否达到由实际缓存时长单独判断。

### 6.4 本地智能建议器

智能层只处理匿名聚合数据，不调用在线服务。ISO 使用真实 WebDAV ISO URL 计算来源哈希，
不得采集 localhost M2TS 地址或保存 URL、令牌和认证头。默认开启“应用智能优化”；关闭时仅记录建议，最终策略与确定性基线一致。达到
`minSamples` 且应用开关开启后，建议也只能在硬内存边界、
档位、TS 规则和 ISO 总预算内调整引擎输入。码率桶最多 256 个，来源画像最多 128 个，按旧
记录淘汰。读写串行并用临时文件替换；采样回调不等待磁盘写入。建议器超时或永久不返回时
记录诊断并回退基础策略。

## 7. OpenList/AList 恢复

该功能默认关闭，并与普通 WebDAV 播放解耦。已核验版本使用能力矩阵；未知版本保持
`unknown`，再由实际端点响应收窄，不能把未知版本乐观当作完整兼容：

接口语义以 OpenList／AList 官方认证 API 文档为依据。

1. `GET /api/public/settings` 尝试读取版本，失败不阻塞；已核验的 AList/OpenList 版本
   映射到 `OpenListCapabilities`，设置页分别展示搜索、索引进度、增量更新和存储恢复；
2. 先对原媒体地址发起一字节 Range 探测，已恢复则不刷新；第二次 MPV 错误触发恢复时
   若地址仍可读取，则返回 `terminalNotLinkFailure` 并停止本次自动恢复，不进入第三次重启；
3. Token 为空时调用 `/api/auth/login`；仅 HTTP 或 JSON `code` 为 404/405 时回退
   `/api/auth/login/hash`；
4. hash 密码是
   `sha256(password + "-https://github.com/alist-org/alist")`；
5. 管理 API 的 `Authorization` 直接使用 Token，不添加 Bearer；共享
   `OpenListApiClient` 要求 HTTP 2xx 且 JSON `code=200`，并为连接、发送、接收及同源重定向
   共享一个总 deadline；能力探测发生 transport timeout 时立即失败关闭，不使用微小剩余
   预算继续发送下一跳请求；
6. `POST /api/admin/storage/load_all` 后轮询 `/api/admin/storage/list`；
7. 最后轮询真实媒体地址，确认 Range 可读后才报告恢复成功；准备结果使用 `ready`、
   `retryableFailure` 和终止型结果表达后续处置，不以一个布尔值混合不同语义；
8. 前两次仍无法恢复时，第三次只允许重启本机、监听端口与进程身份一致，并以标准
   `server --force-bin-dir` 运行的 `openlist.exe` / `alist.exe`。软件在连接成功、用户
   强制刷新和播放启动时更新进程身份；重启前再次核对 PID、可执行文件、命令行与控制台
   成员，通过 Ctrl+C 触发服务自身的优雅关闭，确认旧 PID 退出后才重新启动。捕获身份按
   规范化 origin、解析后的本机地址和端口分键保存；重启禁止跨目标回退，发信号前还要再次
   证明目标监听器的 OwningProcess 与记录 PID 相同，地址或监听器歧义时失败关闭。同一物理
   地址和端口的并发重启共享一个在途结果，只发送一次关闭信号并启动一次进程。

本机重启目录由每个服务器档案的 `openListRecovery.restartDirectory` 控制：
`userProfile` 为默认（含旧配置缺失字段），使用当前进程 `USERPROFILE`；`installation`
使用已校验监听进程的 exe 父目录。成功连接后即后台捕获身份，不要求已打开恢复开关；
后台地址未填时使用 WebDAV 地址识别。路径沿用按 origin/本机地址/端口隔离的进程内身份
记录，软件重开后重新识别，不将磁盘上的历史 PID 或路径作为重启授权。重启前重新探测
身份并在停止前检查工作目录存在，再将确定的目录传入隐藏启动的 `Start-Process`。
保留 `server --force-bin-dir`，不改数据目录；目录模式同时进入播放启动快照，防止切换
服务器档案后使用新档案模式。凭据重载保留这一非秘密字段。

管理 API 最多跟随 5 次同源重定向，跨来源立即拒绝，防止 Token 外发。媒体 Range
探测可跟随网盘签名地址，但 WebDAV Basic 仅在原来源发送。相同后台与同一凭据的在途
刷新合并；成功冷却按后台、凭据和媒体地址隔离，并且只有目标媒体最终可读才记成功；
每个会话最多恢复 3 次并保持独立状态。每次初始启动还会冻结
`PlayerConfig`、`serverUrl`、恢复配置、`profileId` 和 WebDAV 凭据，后续取链、重启、
重拉起与进度写入只使用该快照，不受播放期间切换档案影响。安全关闭失败、控制台还
包含无关进程或退出超时时直接停止，禁止回退 `taskkill /F`。远程、反向代理、Docker、
Windows 服务及非标准启动方式不会被自动重启。2FA 返回时提示用户填写 Token。

异常必须收敛为 `OpenListRecoveryResult`，不能从播放器监听回调抛出。

## 8. 界面行为

AppTheme 集中维护三级文字层级：暗色标题为纯白 w600，正文为白色 85% w500，说明为白色 55% w400；浅色使用主题文字。普通行与设置卡片使用 4% 柔光悬停反馈，主按钮、开关与激活胶囊共用 colorScheme.primary 的明暗蓝色基准；SPButton、详情播放按钮和浮动滑块的微光阴影由 AppTheme.accentGlow 提供。布局、材质、滚动、动画与组件复用遵循项目既有的界面组件与主题约定。

设置页使用顶部横向分类栏，依次提供服务与连接、播放设置、媒体记录、影视库、缓存与存储、诊断与维护、外观和通用八个分页。本地挂载管理位于文件夹页的本地文件夹页签。
分页由统一的页面描述列表注册，新增分类时只需补充页面元数据与内容构建器。每个分页拥有
独立表单、滚动控制器和显式滚动条；页面级滚轮兜底保证鼠标位于表单或空白区域时仍能
滚动，并通过统一事件解析避免重复滚动。保存仍一次提交全部配置；隐藏分页校验失败时会
自动切换到对应页。
当前选择只缓存在进程内，退出设置页后再次进入仍显示上次分页，软件重启后恢复服务与连接页。
设置内容最大宽度为 1200；顶部提供统一的“保存全部配置”入口。
`SettingsColumns` 根据可用宽度与文字缩放将分组并排或换行，使用稳定的 Wrap/SizedBox
结构保留跨断点的输入状态。字段配对同样保持结构，紧凑控件样式仅作用于设置页。

通用页最底部提供独立的“配置管理”区域；“重置全部设置”必须经过确认，随后将统一
配置及基础缓存策略、智能缓存策略、缓存过期策略恢复为内置默认值。统一配置的主文件与
恢复备份会同时写入默认值，避免主文件损坏时恢复出重置前的连接信息。该操作不调用缓存
清理服务，不删除目录缓存、续播记录、学习数据或其他运行时文件，也不中断当前连接与
正在播放的会话。
基础设置页提供显示语言选择，支持简体中文、繁体中文、日文和英文。配置字段 `language`
使用稳定值 `zh-CN`、`zh-TW`、`ja`、`en`；缺失或未知值回退简体中文。保存全部配置后，
应用根节点立即更新 `Locale`，项目文案和 Flutter 内置控件语言同步切换。版本 3 配置升级时
先按既有规则生成迁移备份，再补入 `zh-CN`，不改变其他设置。版本号、数量、状态等运行时
内容通过本地化模板填充，避免动态拼接文本绕过翻译目录。
应用生成的动态错误优先按完整模板匹配，错误与提示参数递归进入同一翻译入口；文件名、
路径、端点和数值参数保持原值，未匹配模板的文案沿用已有受控片段翻译。
缓存页的“缓存过期时间”写入独立 `cache_expiration.json`；保存后各缓存通过策略提供函数
读取新值，不需要依赖或重建设置页。滚动位置不写入磁盘，并受可配置空闲时间和 LRU 上限
约束。
缓存页按类别提供清理入口，各操作均需确认，并在播放器运行或 ISO 会话身份未知时拒绝执行：

| 入口 | 范围 |
|---|---|
| 全部清理 | 以下四类缓存，保留媒体中心收藏、历史及学习数据 |
| 目录缓存清理 | Hive 目录快照与访问型索引 |
| 元数据与图片清理 | 媒体探测元数据、影视资源探测结果、TMDB 图片缓存及蓝光结构缓存 |
| 播放进度清理 | 光盘续播进度、未被媒体中心引用的普通视频／音频／影视播放进度、临时播放点及底栏继续播放记录 |
| 临时文件清理 | 播放器会话文件、脚本及其他运行时临时文件 |
| 学习数据清理 | 独立清空智能缓存聚合存储 |

清理使用已打开存储的 API，保留 Hive／SQLite 文件、配置目录、影视目录与作品匹配、人工观看状态、自定义封面和背景。
新旧媒体中心的收藏、历史、继续播放记录与 STRM 进度由其原有按钮管理。设置清理保留媒体中心引用的普通视频、音频及影视 SQLite 正式／临时进度，匹配复用来源隔离和单次目录索引，暂时无法解析的来源保留已有进度。播放进度清理和全部清理删除普通／影视分支的 ISO `watch_later`，重置 ISO 目录的最近标题、本地蓝光续播标题及进度，保留光盘选集、顺序、履历和影视光盘进度迁移标记。本地 ISO 字幕会话仍按进程身份验证回收。
学习数据清理和数据库维护不依赖 ISO 模块。
所有新增或修改的滚动区域统一复用 `DirectoryScrollView` 及其显式控制器；不新增默认 `Scrollbar`，也不让滚动条与内容使用不同控制器。
Windows 的普通页面滚轮由 `SmoothWheelScrollController` 在实际 ScrollPosition 上执行短时平滑滚动。启用平滑时，鼠标滚轮的实际步长为系统原始 delta 的 1.3 倍。每段行程用单调三次 Hermite 曲线衔接起点与目标，普通一格在约 105ms 内收敛；同向续接从曲线在事件时刻的位置起算，把尚未渲染的位移留在新曲线上，起点速度取积压距离除以 80ms，并以 14000 逻辑像素／秒封顶，更长的积压按距离延长时间而不是在固定时长内瞬移。积压预算为 2400 逻辑像素，高速连滚的每格输入全部计入。
命中及边界交接继续使用 Flutter 的方向规则、滚动物理和 PointerSignalResolver，每个位置独立持有滚轮目标和活动。同向输入在未完成目标上累计，反向输入从实际 offset 起步。触摸、触控板平移、按键、拖动及位置恢复沿用各自的 Flutter 活动。Windows 或 Flutter 要求减少动画时使用即时滚轮。
开发构建与便携版均复用 `AppPaths` 的可执行文件定位规则，不依赖启动时的当前工作目录。

登录页的档案名称、地址、用户名和密码控制器在 `initState` 同步读取活动档案，标签统一固定为
`FloatingLabelBehavior.always`。因此从右上角退出返回登录页时，不会先渲染空控制器再
异步填值，也不会出现标签瞬间落入输入框文本的重叠。存在多个档案时显示选择器；切换只
更新候选表单，真实认证和配置保存成功后才改变活动档案；“新建档案”使用与地址、账号
无关的新 UUID。

浏览页显示列表与播放基础列表分离：隐藏扩展名、搜索、右上角临时排序和滚动位置只影响
当前显示；字幕候选、稳定播放顺序和会话索引使用后台全量列表。默认排序设置持久化，
临时排序和滚动位置不持久化。隐藏后缀开关和列表分别保存；设置页列表统一显示为
`.ass, .mkv`，输入时必须使用英文逗号分隔，关闭开关后列表内容仍可编辑和保存。

`MediaLibraryStore` 在 `stream_path_data/library/media_library.json` 中用一个版本化 JSON
保存收藏、最近目录和长期播放历史。新档案直接使用稳定 `profileId` 作为来源标识；旧单账号
迁移的档案 ID 仍由去除 userinfo、查询和片段后的规范化服务器根地址与用户名生成 SHA-256，
以继续关联既有资产。个人资产不保存密码、Token、签名参数或旧播放 URL。读改写在
单实例队列中串行执行，并通过临时文件原子替换。损坏文件在首次 mutation 前必须先保存并
逐字节核验唯一 `.corrupt-*.bak`；未来 schema 版本和瞬时读取失败禁止写入，不能用空状态
覆盖原始字节。读取或写入失败仍不能阻断浏览和播放。最近
容量设置保存在统一 `stream_path_config.json` 的 `mediaLibrary` 节点，并在模型解析和 Store 写入
两层收敛系统硬上限。默认收藏每个来源最多 2000 条，继续播放每个视频/音频分栏最多显示
500 条，最近播放每个分栏最多保存 500 条，最近目录每个来源最多保存 100 条；系统硬上限
依次为 2000、500、2000、500。降低收藏、最近播放或最近目录上限后立即淘汰最旧记录；继续
播放上限只限制派生列表的读取与显示，不复制进度数据。

媒体中心固定分为“收藏”“继续播放”“最近播放”“目录”四页，视频和音频使用独立分栏，
STRM 归入视频。收藏页默认媒体分类按作品展示海报，与原视频／音频／ISO 分类并存；媒体收藏进入作品详情，资源起播按影视库既有路径处理。其他资产打开媒体时只向浏览页返回父目录、文件名和媒体类型；浏览页重新
加载完整父目录、确认真实条目存在后调用原播放入口，因此稳定播放列表、字幕、LRC、封面和
STRM 安全校验不被旁路。播放器成功启动和现有状态监控检测到切集或切歌后，浏览页才旁路
更新长期历史。同一视频或音频播放会话始终复用一条媒体中心记录，切集或切歌只更新该记录的
当前条目；退出时也会根据本次会话最终的有效集数补齐视频历史，切集不沿用上一集的进度采样。
视频退出时，仅当前列表最后一项达到 99% 或整份列表自然结束时移除续播会话。
非末项达到 99% 后退出，复用切集路径将同一会话的当前文件、列表位置和媒体中心记录调整到下一项，清空上一项采样。
普通视频按来源及真实路径读取下一项进度，缺少记录时保存 0 秒；STRM 新条目使用 0 秒快照，不解析指针文件。
已收敛且无 PID／IPC 的普通视频会话不参与状态同步，其他会话运行时也保持保存的续播目标。
播放器关闭后再次启动会获得新的播放会话，即使目录和文件相同也会创建新的记录。
个人资产和 SQLite 进度成功写入后发送轻量的进程内通知，媒体中心保持打开时
按当前来源只刷新对应历史或 URL；本地蓝光服务只转发当前蓝光会话和全库清理通知，ISO 后台
读取期间保留已有继续播放列表。首次有效播放状态、暂停或恢复、自动切集或切歌会立即保存正式进度，
连续播放最多每 10 秒保存一次。切集或切歌继续复用现有 JSONL 与 `watch_later` 合并，退出同步
仍是最终进度来源。继续播放最多八路分批读取现有视频
`getResumeProgress()` 和音频 `getProgress()`。视频保留已落库的 0 秒记录，点击后从头播放；
音频过滤 0 秒及片尾，无进度记录不显示。普通视频和 STRM 仅在当前列表最后一项达到 99% 时
过滤完成进度；缺少列表信息的旧记录按单项处理。
底栏与媒体中心共用 `AppLocalizations.playbackDetails`：多项视频／光盘显示当前第 N/M 集，
音频显示第 N/M 首；单项或未知数量隐藏数量，进度不足 1 秒隐藏时间。普通视频和音频的
`MediaLibraryRecord.playlistIndex`／`playlistCount` 在启动、切项、切季及退出收尾时记录真实列表位置与长度，
不从文件名或目录数量推测。缺少字段的旧媒体中心记录保留时间显示，后续播放时补齐列表信息。

`ContinuePlaybackSubtitle` 复用视频／音频 SQLite、ISO 与本地蓝光进度接口及现有变更通知，
按来源身份和真实路径读取底栏信息，不新增轮询或媒体正文读取。本地光盘的 Title 数量在无进度时仍可由会话快照提供。
STRM 使用 `MediaLibraryRecord.strmPositionMs`／`strmDurationMs` 显示快照；快照随既有进度保存节奏和退出同步更新，
媒体中心及底栏无需后台解析 STRM，不保存真实媒体地址、凭据或签名参数。切项只接受匹配来源、会话、文件名和列表位置的快照，
自然完成沿用继续播放隐藏标记，清除缓存通过 `clearStrmProgress()` 清空快照并保留长期历史。
远端缺失或暂时不可用时只提示，不自动删除收藏和历史。

设置页的媒体记录分页提供覆盖所有来源的收藏、继续播放、播放历史和目录历史分项清理。清空继续
播放只给现有长期历史写入隐藏标记，保留最近播放、SQLite、`watch_later` 和正式/临时续播点；
同一播放会话后续切集或重新起播时会清除此标记。清空最近播放会删除当前来源的视频和音频长期
历史，因此对应的媒体中心继续播放入口同步消失，但底层进度仍保留。清空收藏或最近目录不影响
其他资产。所有清理操作都必须确认，并通过 `MediaLibraryStore` 原有串行原子写入执行。

影视目录数据库版本 6 的 film_watch_state 独立保存普通视频／STRM 观看状态，身份为来源＋作品＋季集号（电影使用 -1／-1）；升级前复制数据库备份。同源版本共享状态，99%／自然 EOF 标记已看后重新观看仍保留已看；人工未看可以重置。FilmWatchOverlay 在作品、季、单集、收藏与续播封面统一显示；播放进度为叠加于完整封面底边的 4px 主题强调色细条，端头 2px 圆角、底轨透明，无末端圆点，未播放区域保留封面图像；聚合按已入库的不同集数计算，跨来源合并取同集最高完成度，来源筛选仍读取独立状态。作品只汇总正季，只有 S00 时汇总 S00。ISO／BDMV 的 film_disc_watch_state 按资源 ID＋作品 ID 保存整片手动标记，来源由资源身份隔离；没有节目级自动完成推断，每张剧集光盘作为独立汇总单位，未知季光盘参加作品汇总，电影版本汇总取最高完成度。更换关联作品读取对应作品标记。人工普通视频操作清理两个媒体中心的同集版本正式／临时进度与 watch_later，推进相应继续播放目标；manual_at 跨重启拒绝旧样本，光盘操作只写标记。作品封面与详情主封面菜单覆盖当前作品所有季，季封面使用定位 PopupMenu，多个来源显式选择一个来源。AppState.getFilmCatalogStore 独立于界面、刮削和媒体探测初始化，两套历史和续播存储继续隔离。

影视库主页拥有独立 ScrollController、唯一 Scrollbar，关闭自动滚动条，复用 DirectoryWheelScrollRegion 的 pointerSignalResolver 兜底；列表优先处理滚轮，外层只接管未处理的事件。海报墙按标题、收录时间、年份或 TMDB 评分排序，并可独立切换升序或降序；年份和评分缺失的作品固定尾排，切换字段时采用该字段默认方向（标题升序，其余降序），分页筛选签名包含排序模式与方向。FilmSectionSettings 在保存期间显示本次栏目值，保存成功后发布偏好并异步刷新，保存失败回退并使用已有错误提示。MPV 视频与本地／WebDAV 光盘启动参数最后指定 fullscreen=yes；普通视频与本地光盘的 file-loaded 状态脚本设置 fullscreen，保持换表后的全屏状态。

媒体中心与浏览页控件只使用 `ColorScheme`、`GlassTokens`、`GlassSurface` 和
`showGlassDialog`，经典、Acrylic、Mica 三种外观共用同一业务结构；不得增加独立材质判断，
也不得在虚拟列表条目上叠加模糊层。

音频下边栏与视频下边栏使用不同会话集合和服务，但在同一底部区域呈现。每种媒体各自
最多保留两个会话；音频栏支持打开中、正在播放、暂停、继续播放、切曲同步、关闭和
右键删除。音频历史或数据库初始化失败时仅禁用音频入口并提示，视频浏览与播放继续工作。

界面主题集中在 `presentation/theme/app_theme.dart`，固定使用深色主题与中性石墨底色、冷蓝主色、
少量青绿与琥珀语义色，并统一亮暗色阶、边框、圆角和控件尺寸；系统强调色暂不参与主题生成，
用户可在设置中选择强调色预设或自定义颜色。视觉优化只作用于表现层：目录
仍使用无逐项动画、无额外状态的虚拟列表，表头与文件区共用一张连续的高一阶内容面；
悬浮反馈由同层 `Material` 绘制，播放底栏的悬停只重建对应底栏。主题与布局不得反向
依赖或改写连接、缓存、播放和配置逻辑。

可选磨砂样式由 `AppearanceController` 与 `WindowAppearanceDriver` 隔离原生调用，只使用一层
Windows 窗口级 Mica 或 Acrylic，不在列表项或卡片上叠加 `BackdropFilter`。自动材质在
Windows 11 优先使用 Mica，在 Windows 10 使用 Acrylic；显式 Mica 不可用时回退 Acrylic
并记录材质降级，显式 Acrylic 不会被自动替换为 Mica。`GlassTokens` 定义
`base`、`chrome`、`content`、`raised` 和 `floating` 五级表现层材质；`GlassSurface` 只负责
绘制颜色、边框、内高光和有限阴影，不持有业务状态；raised／floating 且未指定显式底色的表面顶部使用向下渐隐的白色内高光，暗色 Alpha 0.035、浅色 0.10，止点 0／0.38。主题入口把窗口实际生效材质传给
`GlassTokens`：Acrylic 的模态层保留适度透视和背景模糊，Mica 的模态层使用更厚实的表面、
更弱的柔化和阴影。确认对话框由 `showGlassDialog` 统一提供一层逐帧变化的背景模糊，遮罩
颜色、模糊半径与弹窗本体分别使用连续曲线，避免完整模糊在首帧突入，也避免为多个子表面
创建离屏渲染。深色玻璃使用冷灰蓝色层，窗口材质的 tint alpha 为背景密度配置的 0.8 倍；
设置分组与目录列表在磨砂模式使用无投影的 `raised` 表面承载文字，侧栏仍保留较轻的背景透视。
设置输入与选择字段使用固定在控件上方的标签；短反馈 `SnackBar` 使用接近不透明的底色与细边框。
分段选择控件统一使用冷蓝主色，青绿与琥珀只保留给语义状态。业务页面不判断具体系统材质。
滑块只更新设置页本地状态，保存时才调用
窗口接口；原生效果成功后主题才切换为半透明表面，初始化或应用失败则保留当前有效样式。
`WindowAppearanceDriver` 通过同一原生通道读取 Windows 主版本、内部版本、桌面合成、系统
透明效果、高对比度、远程会话、Mica 支持与 DWM 实际背景类型。`AppearanceController` 分别
保存用户请求样式、材质偏好和窗口实际材质；系统条件不允许窗口材质时只把本次显示降级
为不透明界面，不改写用户已保存的磨砂选择。设置页的兼容性卡片只展示上述只读状态并允许
重新检测，不接入业务状态。
界面始终使用深色主题与深色窗口材质，系统明暗模式或强调色变化都不重建主题和窗口材质；
系统强调色读取暂时停用，原生 `getSystemAccent`／`accentChanged` 通道保留。

窗口保留标准 Caption 与可缩放边框以使用 Windows 原生放大／还原合成动画，并申请
Windows 11 圆角；系统按钮绘制关闭，保留系统菜单对象，通过 Alt+Space 或标题栏右键打开。
标题栏由表现层自绘（`presentation/widgets/window_title_bar.dart`），最大化客户区覆盖当前显示器工作区 `rcWork`，
经 `streampath/appearance` 通道提供全屏/最小化/最大化/关闭操作，最大化状态由 `WM_SIZE` 推送同步。全屏使用 `WS_POPUP` 与当前显示器的 `rcMonitor`，保存并恢复窗口样式与 `WINDOWPLACEMENT`；覆盖任务栏区域、关闭窗口圆角与缩放命中，退出恢复原位置和最大化状态。`fullscreenChanged` 同步按钮图标，F11 切换、Escape 退出；DPI 或显示器配置变化时重新匹配显示器边界。
磨砂模式下，标题栏使用页面 AppBar 与 Scaffold 的等价半透明合成色，使两者最终观感一致。
Windows runner 通过 `WM_NCCALCSIZE` 将 Flutter 客户区扩展到窗口最上方，由同一个磨砂标题栏
直接绘制圆角区域；原生框架保持 `COLOR_NONE`。`WM_NCHITTEST` 为边缘
保留八方向缩放，并让标题栏空白区返回 `HTCAPTION`，因此拖动与双击最大化使用 Windows
原生语义，右侧窗口控制按钮仍由 Flutter 响应。
窗口装饰始终关闭 DWM 原生边框；`WM_NCACTIVATE` 先重申无边框状态，再以 `lParam = -1`
交还 Windows 更新窗口材质激活状态，仅跳过过渡帧的非客户区重绘，
保留阴影、圆角、缩放边缘和磨砂聚焦效果。
四个窗口控制图标使用同一视觉框和前景色；全屏采用四角直线矢量，最小化、最大化／还原和关闭采用 Windows `Segoe Fluent Icons` 的 Caption
字形；旧系统回退 `Segoe MDL2 Assets`，由系统字体栅格化保持原生比例与 DPI 细线观感。
标题栏位于 Navigator 之上，其 Tooltip 依赖一个额外的空条目 Overlay 提供挂载点。
窗口关闭等待后台任务结束后回复原生；扫描操作的错误由发起调用方接收，关闭与写入暂停使用独立的完成 Future 同步任务结束。隐式队列的控制恢复及退出暂停命令只作用于保有 IPC 管道的会话，已结束会话的队列快照供显式续播使用。
非 Windows 构建继续使用系统窗口装饰。

Windows 普通页面路由使用 30 个逻辑像素的水平 Shared Axis 过渡，进入 220ms、返回 180ms，
按导航方向先以 30% 时间淡出退出页，再以 70% 时间淡入进入页，曲线使用 easeOutCubic／easeInCubic。
State 持有并释放 CurvedAnimation，支持父动画交接、中途反向和委托转场；主题底色按透明度补偿，
push、pop、replace、返回结果及清栈语义由原 Navigator 管理。

影视详情、精选、合集、关联作品、播放列表与待整理子路由使用 StreamPathTransitionContent，
冷进入只挂载纯背景轻壳，不绘制标题、返回按钮、骨架块或顶栏分隔线；路由首帧测量与运动期间保持轻壳，提交静止的
结束帧后在下一帧挂载正文。StreamPathTransitionScope 仅在过渡开始、结束时通知展示层，
已挂载页面保留 State；控制器通知和页面异步 setState 在运动期间合并展示更新，数据保存、扫描及播放继续运行。
背景文件解析、Provider.resolve、补边和取色采样遵循同一门控；首次背景静态提交，后续同页换图仍为
220ms easeOutSine，保留旧图、代际校验和最多两张背景。封面点击、悬停与焦点只执行当前交互，
不预解码下一页背景；原图、DPR、4% 放大上限、材质与缓存预算保持。
自定义背景由 AppBackground 持有并绘制在窗口标题栏、侧栏及全部 Navigator 下方，影视库、文件夹、
媒体中心与设置共用全窗口 AdaptiveFilmBackdrop 及已解码帧；背景路径沿用影视目录库的原有保存方式。
页面 Scaffold 与标题栏在自定义背景下透明，子路由轻壳透明，常驻背景作用域内关闭转场底色补偿。
未设置背景时沿用主题材质底色；详情与精选橱窗保持各自的影片背景。

影视库主页的作品卡片与筛选墙在封面已解码且完整可见时使用 FilmConnectedDetailRoute：
保留内层 Navigator，由 FilmLibraryShell 持有并释放 FilmConnectedHeroController；仅共享详情路由参与 Hero 预布局。每个卡片实例的
FilmPosterAnchor 为唯一 tag；Hero 在独立 Overlay 内以 420ms easeInOutCubic 移动，起点包含悬停变换，
返回重新读取源位置、裁剪及响应式尺寸。源封面未就绪沿用普通轻壳路由；源卡片卸载、过滤或移出视口时返回淡出，
不飞往旧坐标。详情沿用 FilmDetailPage 的现有布局，封面外的信息区域使用 SkeletonScope／SkeletonRegion，
以真实控件的布局矩形绘制同位置骨架。资料及已挂载图片首帧就绪、首个布局帧后至少 700ms 且切页静止后，
用 240ms easeOutCubic 统一替换；缺图和失败沿用原文字占位或重试入口，返回及同页刷新不重放骨架。
资源查询、播放进度初始化、徽标和背景解码在运动结束后启动；普通详情入口在原轻壳结束后进入同一骨架，
首张背景以现有 220ms 曲线渐显。共享路由在存续期间监听已解码的 w342 图片流，供往返飞行与落位卡片复用，详情静止后使用 w500 与源 Provider 回退，
缓存容量、画质、材质、播放及数据库路径不变。骨架框架由 skeleton_scope.dart 提供，SkeletonLoadBoundary 报告
已挂载异步组件的就绪状态。

新媒体中心的收藏、继续播放、最近播放，以及影视库的分类、来源、搜索与合集／关联作品海报网格共用 FilmPosterWall。
作品与合集使用原 350px 网格行，播放记录使用原 400px 网格行。资料就绪后，封面与每行标题、年份、季集或进度按卡片
自己的布局矩形绘制骨架。首次查询期间保留页面框架，结果到达后按实际条目数量、标注行数和文本宽度布局。
网格骨架至少展示 120ms，在资料和切页运动就绪后使用 240ms easeOutCubic 渐显正文。单张图片独立等待首帧，
沿用自身的占位与重试。网格沿用原滚动控制器及按需构建，显示空状态或错误时使用对应页面的反馈。

竖版封面按页面区分圆角：影视库作品卡、合集、关联作品、详情主海报与共享转场为 17px，每日精选／合集橱窗竖图为
外 14px、内 12px，作品脉络卡片为 12px，媒体中心续播与最近播放卡片为 18px，元数据候选图与缓存封面选择格为
12px，视频缓存 44×66 缩略图为 6px，关联弹窗、匹配候选等小封面保持 8px。FilmPosterHoverSurface 默认使用
1.5px 内描边、深色白 13.5%，演职人员圆形头像保持 1px、10%，分类卡片与媒体来源封面保持不绘制描边。

文件夹标签与媒体中心页签由显式 TabController 与 StreamPathSectionSwitcher 承载，只支持标签点击及键盘切换，
正文不处理左右拖拽，媒体中心不再保留整页水平滑动或拖拽切页。局部分类按顺序进行 220ms／30px 分段淡出淡入，
冷分类在静止帧后初始化，连续选择只保留最新待切换目标。已访问文件夹标签保留 State、控制器和滚动位置，
隐藏页的展示更新在再次显示时提交；媒体中心页签在运动结束后重建正文，不保留已访问页签的展示状态。
设置分类复用同一切换宿主，保持只挂载一组表单，草稿、校验、保存、分类记忆与滚动控制器由 SettingsPage 持有；
保存期间的无效草稿定位使用即时挂载。

Windows 启动在数据迁移与恢复完成后，与本地存储初始化并行执行一次影视背景 shader 预热，
UI 首帧前完成。预热仅使用 64×36 固定 RGBA 图和 256×144 离屏画布，覆盖背景高质量采样及单层 dstIn 椭圆渐变；临时图像与绘制输出及时释放，图片缓存预算、原图质量和页面绘图保持原契约。

影视首页、收藏、作品列表和详情人员入口在对应路由的 `completed` 完成后恢复 chrome。
恢复动作归属于该入口最新打开的路由，并要求父路由仍为 `isActive`，保持快速重入、弹窗
和嵌套页面的侧栏、标题栏状态与当前导航一致。

### 8.1 影视目录库
剧集版本由 `FilmVersionIndex` 按稳定来源、作品资源包目录及明确版本标签归组；季目录与特别篇分类目录只参与组织，技术探测结果与各集文件顺序不参与身份。`film_resource_versions` 保存人工归属及服务器派生版本资料，人工结果优先且扫描保留；无法确定归属的重复文件通过现有映射操作指定版本。`catalog_preferences` 按作品身份与来源视图保存 `FilmVersionSelection`，包含全剧默认值及单季覆盖，整剧选择原子清除覆盖；串行写入成功后才更新页面。详情使用 `FilmDetailDropdown` 选择全剧与当前季版本，季号仍由 `FilmSegmentedControl` 与原滚动容器切换；保存失败时恢复对应下拉字段，按逻辑季集保留卡片身份。作品仍有挂载来源时，详情按这些来源的资源计算版本；默认版本在整部作品的资源中无对应项时，页面按现有默认选版规则取用剩余版本，单季覆盖仅应用仍存在的版本键，已保存偏好保留。所选版本缺少个别集数时隐藏这些集数；该版本仍属于作品但缺少当前季时，保留零集提示并提供本季仍存在的版本选项。

影视库映射剧集起播携带 `FilmPlaybackContext`，其选择快照贯穿隐式队列、旧列表、恢复与预取，每个逻辑集只解析选定资源及自身缓存。续播记录按实际资源隔离进度；修改偏好不打断活动播放器，再次起播时正常结束对应旧版本会话。跨来源播放段只在已确认自然结束后保留待接续目标，完成进度同步、MPV 退出确认与主窗口激活后通过 `SPDialog` 决定继续或稍后；下一来源成功加载前保留待接续记录。待接续状态随播放历史持久化，同一代际自动提示一次。未映射资源、整盘 ISO／BDMV 与自定义播放列表保持各自既有播放契约。

影视资源列表、作品资源／季计数、待整理计数、分类及来源封面只枚举 `availability = present` 的版本。已由完整成功的全量／范围扫描确认缺失的旧版本不展示；`resource(id)`／原路径查询仍保留缺失记录的身份、人工关联与观看状态，以便文件恢复后重用。作品元数据、收藏、独立播放记录及播放列表中的用户顺序保留，失败／取消及增量扫描继续使用原缺失判定规则，不新增逐文件检查、网络请求或启动扫描。

元数据编辑通过统一弹窗作用于作品、季、单集与资源，编辑目标由 `FilmMetadataTarget` 明确标识。目录库 schema 12 在资源行保存 `metadata_override_json`；作品与季集在资料 JSON 的 `_manual` 内保存 `source` 来源快照及 `patch` 人工字段补丁。缺少补丁键表示沿用来源，空值或空字符串表示明确清空；图片空字符串表示不显示，并阻止图片继承。来源写入后重新合并人工补丁，现有 SQL 查询及人员索引使用有效资料，名称排序使用非空 `sort_title`。作品合并及逻辑导入中，目标已有人工字段优先。字面资料、图片和季集映射写入本地目录库，保留作品身份、文件路径、既有观看进度及实际播放时长。

剧集作品的「季集调整」从当前来源范围内读取已启用目录的可用资源，逐文件保存 `season_number`、`episode_number` 和 `episode_mapping_origin=manual`。季集草稿、元数据字段补丁及受影响来源的播放列表补齐共用写事务。保存时校验资源绑定版本、作品、当前季集和可用性。Jellyfin／Emby 同步保留同作品资源的人工映射，服务器资料按原有同步流程读取。

`FilmMetadataArtwork` 将选定图片复制到 `library/imported_artwork/<SHA-256>.bin`，以 `FilmImageReference(asset, app, ...)` 引用；人工图片不参与可重建图片缓存淘汰，支持单图最多 10 MiB 的 JPG、PNG、WebP。网址下载不携带媒体来源或 TMDB 凭据，单次处理使用 15 秒 deadline 和取消。共享图片候选采用按需独立查询、缩略图懒加载及语言筛选；来源刷新及图片候选补取不解除人工覆盖。逻辑导入导出携带来源快照、补丁及人工图片，并重映射资料与资源身份；完整数据库恢复保持备份资料。没有现有浏览入口的标签、制作公司等扩展字段保存在资料中。

影片分级保存在作品的 `metadata_json.certification`，缺失时显示 `NR`。TMDB 详情通过同一请求附加电影 `release_dates` 或剧集 `content_ratings`，优先美区、其次原产地、最后按地区码稳定选择；分级的地区码保存在 `certification_country`。NFO 使用 `mpaa`，Jellyfin／Emby 使用 `OfficialRating`。详情使用 `FilmCertificationBadge`；主页 `ratings` 栏目与 `rating:<value>` 筛选复用原分类、来源隔离、作品去重、分页及栏目偏好。已有网络作品在进入详情时通过既有元数据更新入口补充分级，未取得资料时保持 `NR`。

目录管理按原顺序读取当前根目录的启用状态与来源权限；语言、TMDB 凭据、扫描与剧透等全局设置
由设置页面读取。两类页面沿用既有保存、来源权限、缺省值、错误通知与目录刷新契约，
页面保留、背景图片流和缓存预算保持既有约束。

刮削 session 的初始关联快照仅包含逻辑路径键、作品 ID、关联／季集来源、关联版本和季号；SQLite 在同一读取事务中按 ID 每批 512 行建立快照。独立刮削按稳定 ID 游标分批读取可用资源，增量刮削只选择未关联剧集；已提交的匹配结果及对应快照立即释放，未提交、失败和暂停的任务保留。完整作品资料只在同一提交批内复用，跨批重新读取；作品搜索、网络详情及季资料缓存仍由一次任务持有，避免重复 TMDB 请求。增量扫描只读取可用资源的路径键集合。图片入库验证从文件创建原生缓冲区，首帧验证结束后按 Codec、ImageDescriptor、ImmutableBuffer 顺序释放；展示 Provider、原图与既有图片缓存预算保持。

`catalog_preferences.directory_exclusions` 保存全局文件夹名称列表与精确匹配开关；空列表表示不屏蔽，缺省为模糊模式。输入按英文逗号拆分、去除项两端空白和重复项；匹配按目录名称字面执行并区分大小写，模糊模式使用连续子串，精确模式使用完整名称相等。目录入队前和扫描起点均检查名称及目录祖先，命中后不读取该目录或进入子树。扫描和独立刮削在各自入口按当前规则事务移除本根对应资源，包含未匹配及 missing 资源；指定扫描仅清理所选子树，BDMV 按其自身目录路径判断。清理保留作品资料、收藏及独立播放记录，播放列表沿用不可用成员处理；影视库续播过滤同一屏蔽规则。Jellyfin／Emby 的服务器资料不使用目录屏蔽规则，数据库 schema 保持不变。

`AppState.getFilmCatalog()` 在首屏就绪后或首次进入影视页、媒体收藏、影视设置时创建 `FilmCatalogController`，数据库位于 `AppPaths.libraryDirectory()`。`FilmCatalogStore` schema 19 在目录、作品、资源、季集、观看状态及个人偏好表之外维护 `film_collections`、`collection_members`、`work_people`、`server_items`、`server_sync_pending`、`film_playlists`、`film_playlist_items`、`film_playlist_scopes` 和 `film_resource_versions`。已知 TMDB ID 的作品按 movie/tv 与 ID 归组，无 ID 的文件作品按来源及作品目录标识，服务器作品按来源及条目 ID 标识；后来取得 TMDB ID 时在事务中保留资源 ID，并合并人工季集、收藏、人员、合集、播放列表、观看状态与当天精选身份。sourceId 与规范化相对路径标识资源；本地路径键忽略大小写，网络保留大小写，不持久化认证 href 或实际播放 URL。根范围按来源拒绝重叠，网络操作不占用写事务。旧库升级前用 VACUUM INTO 创建完整备份，迁移后校验外键。

`catalog_roots.media_type` 在 schema 14 支持 `movie`、`tv`、`mixed`，作品类型仍是电影或剧集。混合目录按人工关联、可用 NFO、季集标记、作品和分类目录及名称确定资源归属。无年份时用完整名称、原名和官方别名核验。同名剧集通过已提交清单中去重的正季集号核验候选，S00 沿用特典入库流程。精确匹配无结论且有可信近似候选时，资源以 `review_required` 标记入库，主页按作品展示，待整理可确认或纠正。可信年份或正季集号可协助消歧。近似名称同时比较完整标题以及明确分隔符前的主标题，并保持续作编号约束。相似度相同时优先同年候选，再按票数和 TMDB ID 稳定排序。确认保留资源与季集并设置人工关联。

`FilmCatalogScanner` 一次一个根，逐目录串行枚举；`FilmCatalogController.scanRoots` 串行编排用户选择的多个根，每根独立 generation 与逐目录事务，取消在等待元数据凭据后也会再次检查。`LocalMediaSource.fetchCatalogDirectory()` 只读名称和类型，不逐文件 stat，不跟随链接或 Windows reparse point，不写浏览缓存。WebDAV 建库使用 `Depth: 1` 的显式 `displayname`／`resourcetype` PROPFIND，绕过缓存，目录请求间隔至少一秒；不打开媒体、STRM、字幕或字体。扫描结果逐目录在同一事务写入 staging 与正式资源，并将发现的文件交给 FilmCatalogController 持有的独立刮削队列；资源可立即关联元数据，保留资源 ID 和人工关联；完整成功后以独立事务确认普通全量扫描的 missing 状态；增量扫描仍枚举全部视频子目录，以本根现有 present 路径键跳过已收录文件，仅 staging 新文件与重新出现的 missing 文件，提交时不标记其他资源 missing；取消、失败或进程中断保留旧记录与已确认的新资源，不执行 missing 判定；过期 generation 和已移除根拒绝后续写入。独立 worker 通过 FilmScanMetadataSession 复用作品和季请求，applyMetadata 在事务内逐资源核对 binding_version，字段完全相同的作品与季资料不重复写入；网络剧集结果在同根、同目录内最多 12 项小批保存，准备耗时达到 16ms 时停止追加；电影、本地 NFO 模式与 NFO 结果保持逐项保存，错误前已准备的前缀提交后保留错误项与剩余队列；资源与资料变更按批通知主页，任务进度使用独立监听入口，扫描与刮削并行；持续变更通知在 150ms 窗口内合并刷新；刷新在途时保留一次待刷新请求，不使已完成分页结果反复失效。观看遮挡层监听独立的观看状态通知，未变化的刮削资料不触发重复读取；资源关联、季集、观看进度、人工标记和根状态变化仍沿用现有聚合范围；关联作品页合并通知查询，海报墙筛选和翻页仅请求当前作品页，主页栏目与来源封面不阻塞海报结果发布。扫描结束、取消或失败只结束文件生产，队列仍继续处理；已有清单也可单独刮削。管理页每根提供独立的增量扫描与增量刮削入口，增量刮削仅选择当前剧集或混合根内 availability=present、workId 为空的待整理资源，不读取来源目录，电影与已有作品但待映射的资源不进入该队列。暂停或错误保留当前项和剩余队列，应用关闭时唤醒等待并取消请求，等待两项任务结束后释放数据库。递归没有固定层数上限，复用 SpecialVideoPlaylistCollector.directChildPath 的直属路径校验；特典及 Season 0 纳入视频清单；本地与 WebDAV ISO 直接登记，发现直属 BDMV 时将当前光盘根登记为单个资源并停止进入内部，VIDEO_TS 保留在原 DVD 边界。

影片详情由 DirectoryScrollView 的单一控制器驱动 CustomScrollView，头部、季切换、电影版本和特典共享滚动视口。剧集及资源卡片按原列数、宽度和 16px 间距逐行懒构建，SliverVariedExtentList 的行高与卡片共用字号和时长规则；只有展开浮层或菜单操作临时保留所在行，结束后可回收。观看写入按来源和逻辑季集／独立资源传播，在途观看读取按调用时的绑定快照分表、去重，每批最多 200 个身份／800 个参数；技术探测读取每批最多 400 个资源 ID，不持有额外的长期观看状态缓存。人工标记未看同时重置关联内容的剧透揭示。播放进度只更新续播区域，收藏、版本偏好和剧透开关独立于静态资料刷新，季集资料按身份索引。无独立简介的卡片使用文件名槽位，默认单行省略，展开后在同一浮层内换行和滚动显示全文，封面保持防剧透；有独立简介时通过简介揭示，无独立简介时仅随观看状态显示。

`TmdbMetadataService` 只使用固定 `https://api.themoviedb.org/3/` 与 `https://api.tmdb.org/3/`，连接错误或连接／发送／接收超时最多切换一次入口，成功入口在当前实例内优先复用；两个入口均失败继续上报原网络错误。Bearer 仅发送到这两个固定 HTTPS API origin；电影检索使用 `primary_release_year` 过滤年份，剧集检索不使用年份参数；串行元数据请求、合并重复详情／季请求、禁止重定向，401/403 暂停凭据请求、429 遵守 Retry-After。认证、限流、其他 HTTP 状态、证书／TLS 握手异常、数据错误和取消不触发域名切换。`tmdb_http_client.dart` 仅为 TMDB API 与图片客户端读取当前用户 Windows 手动代理，支持统一地址、按协议地址和主机例外；未设置手动代理时遵守 Dart 环境变量代理，不执行 PAC／WPAD。读取结果由 WinHTTP 提供并按要求释放，TLS 校验保持开启；连接超时、网络故障与认证失败分别提示。`TmdbCredentialStore` 使用专用 Windows 凭据目标 `StreamPath/tmdb`，与 WebDAV、OpenList 后台令牌隔离；保存后清空输入，验证使用内存或凭据管理器中的值。`FilmCatalogMatcher` 先提取明确 ID，电影按完整片名与年份解析，TV 保留原文件名季集提示，识别片名时忽略季集前的 4K／1080P 等画质标记；只有季集的文件从所选根内作品目录取名，去掉目录编号与书名号并跳过特别篇等通用目录。冲突 ID 保留待整理。剧集以根下第一层目录（条目容器）为作品身份，容器名称是季、特典或纯数字时退回文件名检索；电影文件名检索失败时用条目目录名再检索一次，先带目录年份再不带；容器检索的数据类错误不影响文件名检索。无 `SxxExx` 标记时用解析结果补全季集（1x01、第 N 话、EP01、番剧 `- NN`），季号缺失取最近的季目录，仍无则按第一季；已含 `SxxExx`、多集、小数集号与三位以上绝对集号保留人工映射。文本搜索先只用完整名称，没有可接受候选时才启用双语拆分，且拆分要求两段分别以中文字符与拉丁字母为主；候选先核验标题／原名，再以 append_to_response 读取官方译名与别名；归一化标点和剧场版标签后允许模糊匹配。剧集中英双名在两部分续作数字一致且两段分别是中文字符与拉丁字母为主体时才能拆分，拆分只补充候选、不推翻完整名称的结论。相似度使用归一化 Damerau-Levenshtein 距离，至少 0.85，领先次选至少 0.08；四字以内的非同名候选、不同续作数字及电影年份不符均不自动关联。完全同名仍须唯一；剧集出现多个同名候选时，以文件年份或所选根内最近的目录年份消歧，后续季年份不限制唯一作品的首播年。最终详情再次核验；歧义由用户确认。查询、标题、详情及季结果在本次刮削任务内复用；TMDB 认证、限流或网络故障暂停刮削队列，目录枚举继续；scrapeError／scrapePaused 与扫描错误独立，用户可在处理问题后继续。扫描根状态只记录目录任务的结果。第一页候选没有结论且满页时补读第二页。`catalog_preferences.matcher_version` 记录已完成的匹配规则版本，版本变化时非人工绑定重新计算，人工绑定与人工季集始终保留；刮削排空后执行结构守卫：同一作品的兄弟容器剧集重叠且去掉版本标记后名称不同时，保留标题证据更强的一方并把另一方退回待整理，特典目录内没有季集标记的媒体按路径顺序分配 S00 编号且已编号的不再变动。TV 目录归属按最近祖先继承，人工关联和人工季集优先；单一 SxxExx 按文件名保存季集号，S00Exx 对应第 0 季；紧随季集的四位年份参与提示提取，S00E02 11.5集等描述性小数集号忽略并采用明确整数编号，实际小数 S/E 编号、多集与冲突标记保留人工映射；本地季集关联独立于 TMDB 是否收录该集。季详情 404 视为缺少官方资料，在任务内复用缺失结果；其他请求错误继续上报。官方集资料存在时显示集名、剧照及日期／时长，缺少时复用作品名称和背景图，不生成虚构集资料。多集与绝对集号使用人工映射预览，季号非负、集号为正且文件属于同一作品即可保存，不要求官方季集存在。关联版本校验拒绝迟到写入。

`FilmCatalogImageCache` 使用 TMDB 配置确认图片尺寸，目标为列表 w342、详情 w500、背景 original、分集 still w300，分别使用 poster_sizes、backdrop_sizes 与 still_sizes；仅允许 HTTPS 的固定 image.tmdb.org 与 tmdb-image-prod.b-cdn.net 图片路径；网络连接、超时或握手中断时最多切换一次，解码并提升缓存后在本实例复用成功入口。HTTP 错误、显式证书拒绝、取消、大小或图像校验失败保持可见错误，不触发切换；无 API 或网盘认证头，禁止重定向。作品详情另读取不带语言过滤的 images，在横图中按像素总量选择最高分辨率，保存路径和原始宽高；详情同时保存 credits、release_date 与透明 PNG Clearlogo；Logo 在刮削资料阶段按固定语言偏好（原产地 > 中文 > 英文 > 其他国家；不使用用户设置的元数据语言）检查，已有路径优先；最多检查六个不同路径，原图不得超过 10 MiB（等于上限允许），超限候选不参与评分；原图下载、解码成功且原始宽度至少 500px、平均明度至少 0.35、厚重像素占比不超过 0.6 时立即采用，像素分析在 isolate 中执行。没有合格项时仅在成功解码项中按既有色彩与分辨率评分兜底，全部失败保存空路径；选择结果以 logo_selection_version 随资料持久化，资料刷新时复用仍在候选中且选图规则版本一致的已验证路径，不触发全库版本迁移，候选列表随元数据保存并按同一优先级排序，用户可在详情页右键固定自定义 Logo，该选择优先于自动结果且不被重新刮削覆盖；presentation_version 标记资料完整版本，在线首次打开旧作品时更新资料。下载最多两项并发、单图 10 MiB、每次连接上限 5 秒、单图两次尝试共用 15 秒总时限，partial 经图像解码校验后提升，专用缓存总预算 512 MiB，原图预留 480 MiB、派生背景预留 32 MiB；首次新图入库时建立文件字节统计，后续按成功提升的图片增量计账，超过预算才重新枚举并按原修改时间裁剪，清理或目录重建使统计失效；配置和有效图片可离线复用。全屏背景统一通过 AdaptiveFilmBackdrop 绘制，FilmDetailBackdrop 与 FilmLibraryBackground 按 FilmBackdropStyle 选择详情、影视库和橱窗的集中式变体。深色宽窗详情的阅读渐变采用多段平滑衰减，并在左上角叠加独立径向暗区，顶部由统一遮罩压暗、底部沉浸，右侧高光与阴影之间不出现转折线；橱窗在明暗主题共用固定的黑色三层阴影：全局平衡层采用左右各 18% 等宽渐变（边缘 Alpha .40）与顶部 28% 高度轻压暗（Alpha .35），中央文本保护层采用左右对称椭圆渐变（中心 Alpha .35、纵向覆盖 80%），底部沉浸层仅在下方 38% 高度由透明渐变至纯黑。阴影集中在 showcase 样式，不按图片构图调整；详情与影视库保留各自样式。详情页的 FilmBackdropTextController 对实际背景层做最长边 256px 的有界采样，包含原图、补边和主题渐变；FilmAdaptiveForeground 汇总标题、元数据、简介等普通文字的实际覆盖位置，按 RenderParagraph 实际文字行框排除对齐留白和空行，再逐采样点比较黑白字的对比度，以达到 4.5 的采样点占比选择黑色或白色，占比差不超过 2% 时保持当前选择，通过同一 220ms easeOutSine 动画切换。文字没有描边或阴影，按钮保留原配色与轻微边缘阴影，透明徽标保持原图颜色；详情页在深色主题下仅对“近乎纯黑（alpha 加权平均最大通道 < 48）且没有自带亮边”的徽标用 `ColorFilter(srcIn, 白色)` 整体渲染为白色，实现直接复用已解码图片、不做逐像素处理；以亮色/彩色为主、主体纯黑但自带白色描边或本身可读的徽标保持原图；详情徽标显示区域为 500×108、内边距 3px 且不裁剪圆角，避免贴边徽标被裁。AdaptiveBackdropLayout 以真实解码像素和视口 devicePixelRatio 计算等比铺满倍率及保留画面比例，原图清晰层最多放大至 1.04；可轻微放大铺满且画面保留比例至少 70% 时采用 cover，否则使用右侧完整原图、单层椭圆羽化和低频补边。窗口连续缩放使用模式滞回，倍率上限始终为 1.04。FilmBackdropBlurCache 从本地已缓存 w780 或原图经引擎缩采样生成不超过 768×432 的缩略图，在 Isolate 内模糊、降低饱和度并编码 JPEG，首次生成安排在当前路由进入完成后；derived_backdrops 以源路径、大小、修改时间和处理版本区分缓存，原子写入、校验损坏、LRU 清理，源图片被淘汰时清理对应派生版本。队列最多一项执行和一个最新候选；清理及关闭拒绝迟到写入。影视库、详情与橱窗共用集中式渐变变体；详情信息区在背景绘制、缩放、主题和补边就绪后重新取色，文件与解码等待保持当前背景对应的颜色。滚动只复用采样数据计算新位置，背景没有变化时不进行新的 GPU 读取。采样只保留一份数值图，GPU 读取最多一项执行，过期结果不提交，页面退出释放图像和监听。背景位于滚动内容下方并随可用视口调整尺寸；原图请求失败时仅复用已有 w780 背景缓存，不额外下载低清图。页面使用本地文件解码与占位；影片封面通过 FilmArtwork／filmCoverFrameBuilder 从首个解码帧起按 Curves.easeOut 在 280ms 内淡入，普通重建保持透明度，实际切图重新淡入，背景由 AdaptiveFilmBackdrop 持有已解码帧交接，透明 Clearlogo 保持原显示链路；SQL 首页每批 60 项，海报网格按需构建；ScrollController 在剩余距离不超过两倍视口高度或 700 逻辑像素的较大值时预取下一批，ScrollMetricsNotification 在布局及窗口尺寸变化后补足，同一请求加载中不重复发起。数据变更刷新保留当前已加载批数，类型、搜索、根、栏目或排序改变时重置；筛选条件变化在首次 await 前清空旧作品，query generation 阻止过期查询覆盖当前结果，普通刷新保留同条件已展示结果；正文没有查询进度条，扫描和刮削仍显示各自任务进度；数据库异常保留可见错误并停止自动翻页，显式刷新可再次请求。支持全部／电影／剧集、名称／原名搜索、影视根 root_id 独立过滤和排序；详情以季海报和分集／电影版本卡片只列真实已登记资源，透明 Clearlogo 等比限制至 90px，失败时显示标题；简介四行可展开，演职人员采用 68px 圆形头像、姓名与角色／职务横向排列，悬停局部缩放至 1.08，右侧通过 ShaderMask 的 dstIn 淡出列表内容，透出详情背景并提示可拖动。详情的分支级 `ValueNotifier<double?>` 保存滚动顶栏进度，AppShellPage 只向 `AppState.filmDetailChrome` 发布当前分支状态；普通页面为 null。窗口 Overlay 使详情背景覆盖完整窗口，通过 MediaQuery 的 32px 顶部间距保留返回与内容位置，窗口控件始终位于顶层；滚动 0～120px 时标题栏与详情工具栏同步增加透明度和模糊。首页与收藏入口在打开和返回时更新所属分支状态，切换侧栏保留详情滚动位置。详情圆形磨砂返回键位于原生标题栏下方 2px；评分、TMDB、年份与时长使用同一富文本基线，主海报与主页、筛选及收藏作品封面共用 showFilmWorkMenu，提供收藏／取消收藏、刷新元数据与纠正作品匹配，纠正入口传入该作品真实资源并复用 FilmMatchDialog；浮层采用 AppTheme.dropdownMenuColor 与 dropdownBorderRadius，背景左侧与底部使用连续渐变；主信息没有独立底板。评分以一位小数和星形图标显示，完整评分与票数保留在 Tooltip；技术标签只使用实测缓存；详情元数据逐项使用 FilmInformationPill（评分、年份、时长、题材、技术标签），题材一词一胶囊，分级标签保持末位。主播放按钮使用主题强调色与 onPrimary 前景，并提供 200ms 轻微悬停缩放和同色微光阴影，收藏按钮采用局部模糊与半透明表面，资源卡片与单集卡片共用同一次绘制底板、细边框和原有菜单；普通电影卡片标题为作品名，次行显示真实文件名称，底部显示上映日期与实测／官方时长，不显示简介与独立播放按钮，状态及技术标签位于封面角标。主页 FilmShelf 的 LayoutBuilder 按实际可用逻辑宽度与既有卡片目标宽度计算最近的整数容量，固定 16px 间距；项目足够时均分宽度填满一行，扩大卡片时同步增加高度以容纳封面，项目不足时使用原尺寸；FilmArtwork 继续以 2∶3 约束海报，不拉伸图片。窗口、侧栏与 DPI 布局变化自动重新计算，仅构建本行可见卡片，通过 keep-alive 保留离屏卡片状态，整页滚轮与竖向滑动条独占纵向滚动，其他项目通过“查看全部”进入海报墙／续播网格；只有演职人员显式启用横向列表。封面播放标记的三角轮廓使用抗锯齿矢量路径与圆角连接，随窗口物理像素比例栅格化，保留 1.8px 圆形边线和轻微阴影。作品标题 14px／w500 单行省略，副标题 12px／w400／辅助色并紧邻标题、无额外间距，各段之间用 ` · ` 分隔，封面卡片以 FilmPosterHover 保持外层占位与鼠标命中区域，内部 FilmPosterHoverSurface 以原占位尺寸为输入，使用 FilterQuality.high 将海报和观看标记放大至 1.05、上浮 6px，并在 200ms 内加深圆角柔和投影；常态 1.5px 内描边、深色白 13.5%，封面 InkWell 悬停填色透明；标题、年份及说明直接绘制并保持静止，放大采用 easeOutCubic、收回采用 easeInOutCubic，快速进出从当前动画进度接续。FilmLibraryPage 使用 IndexedStack 保留主页及续播状态，筛选墙只在当前筛选模式构建；返回主页直接显示已就绪的续播，有效记录为空时 FilmShelf 不占位。续播“查看全部”保留 16∶9 卡片，页头和正文预留同一 sidebarInset，页头下方的“主页”按钮返回；FilmLibraryBackground 在主页与展开页共用全窗口自定义图片、渐变及默认主题表面。栏目默认显示续播、来源、最近添加、电影与剧集；catalog_preferences 保存全部栏目顺序与启用状态，类型／地区／年代由 SQLite 仅投影 genres／origin_country／year 后按原偏好装配，新增栏目默认关闭，查看全部使用与首页一致的 SQL 条件；旧资料的地区栏目依后续元数据刷新补齐。来源封面每控制器从已缓存的本地背景或海报文件随机选择一次，多个可用封面时下一次启动避开上次记录；渲染来源封面不发起图片下载。来源图片与黑色遮罩共用 FilmPosterHoverSurface 变换，来源封面关闭该层描边以保持纯色图片边缘干净，封面名称与底部名称保持静止。来源封面的设置与右键编辑入口复用原目录选择器；改名和在原路径切换为混合保留 ID／关联。修改来源、路径或在单一类型间切换时，先 VACUUM INTO 备份，再重建该根清单。已有资源的混合根需要保留混合模式。root_covers.custom_path 覆盖随机封面，默认删除覆盖；来源封面和背景可选择本地图片或已缓存图，校验后复制到 library/film_custom_artwork，独立于图片缓存。原筛选继续使用分页海报墙。FilmMediaCenterPage 的独立 Navigator 保留全局侧栏与窗口栏，初始化等待与正文均保持 Theme.scaffoldBackgroundColor 表面；新媒体中心只有收藏／继续播放／最近播放，收藏复用 FilmPosterGrid，其余以 2∶3 海报、作品标题与已有季集、时间展示，并按作品标题搜索。页头按钮进入旧 GlobalMediaLibraryPage，返回按钮关闭该路由；两页复用同一 toolbarHeight、TabBar、搜索与来源过滤布局，均关闭该入口的自动返回箭头。旧页保留四页签、媒体／视频／音频／ISO 分类和文件浏览器记录。影视目录管理位于文件夹页的影视库页签，复用 SettingsGroupCard、SettingsProgressPanel 和原扫描操作；全局刮削、首页栏目与探测偏好位于设置的影视库分类。全局背景位于外观的主题与背景分组，目录位置记忆位于通用的文件浏览分组。探测选择框沿用 AppTheme.dropdownBorderRadius。主页默认背景读取 Theme.scaffoldBackgroundColor，随全局纯色／Mica／Acrylic 材质与明暗主题更新；自定义图片覆盖窗口并保留可读性渐变。页头与筛选条透明，FilmLibraryShell 采用透明宿主背景。刮削队列结束递增 scrapeCompletion，AppShellPage 单一监听器调用既有 SPNotice；主页与待整理页通过 FilmCatalogTasks.compact 在 48px 页头的标题右侧显示扫描目录／文件数、刮削处理／匹配数及错误，扫描路径通过悬停提示查看；保留取消扫描、暂停／继续刮削操作，任务独立监听 taskChanges，文字单行省略并适配页头高度；任务行只显示进行中的任务与错误；设置进度容器由扫描和刮削任务各自提供一条进度，不叠加总进度条。来源菜单还显示缓存技术信息；来源不可用、missing、待映射分开显示。

普通影视视频／STRM 起播使用 `VideoPlaybackScope.directory`，经 `MediaLibraryItem`、`PlaybackHistory`、持久化存储和浏览页保存；旧影视单项记录重新起播时也复用完整目录列表，stableKey 保持原规则。FilmLibraryShell 持有按来源区分的 BrowserPage.playbackOnly 组件，通过隐藏宿主复用原有准备、会话监控及控制回调；playbackOnly 宿主选择独立的 film_playback_history.json 与 film_playback_records.json，同目录的旧存储继续服务文件浏览器和原媒体中心；两套会话容量、隐藏与删除分别维护；影视会话同来源最多 50 条，旧会话容量沿用原值。两套记录存储应用统一的 MediaLibraryConfig，影视续播按来源合并视频和光盘后限制显示数量，最近播放按来源及类别限制保存数量。影视作品收藏与旧版收藏分别按来源限制保存数量，跨来源的同一作品共用收藏状态；既有旧记录保持原归属；主页续播卡片只读取影视库记录并复用既有实际进度查询，右键／更多菜单进入宿主原控制链路，通过根 Navigator／Overlay 在当前页弹出并将鼠标全局坐标转换为弹出层坐标；共享入口在异步准备与菜单关闭前只接纳一次请求；删除操作等待对应进程终止或已退出的安全结果，再删除会话和同一 MediaLibraryRecord，存储通知刷新当前续播栏目；终止被拒绝时保留记录并显示原错误提示；已无会话的残留记录也提供删除入口；通过明确的 webDavSource 或 localRoot 绑定来源，起播及续播保持在影视库，内部父目录读取不修改浏览目录记忆。重进先恢复影视库会话与本地光盘记录对应的可用来源宿主，已有网络挂载恢复完成后补充对应来源的续播卡片。播放链路先刷新真实父目录，使用完整 siblings 准备伴随资源，复用原目录列表、特典递归与当前／下一季准备；字幕、字体、外挂音轨、特典范围和自动切季沿用现有设置。同一来源的已有列表条目或列表根目录复用原 sessionId，活动 MPV 通过原 IPC 在列表内切集，状态实际加载后由原 playlist-pos／列表代际协议更新同一续播记录；已关闭会话按所选真实路径重建原列表。命名开启时，FilmCatalogStore 按来源与原路径批量读取已缓存 TMDB 作品、年份和人工／自动季集映射，使用“片名·年份·SxxExx·集名”或“片名·年份”，保留字段内部空格；集名超过 48 个 Unicode 字符时保留前 45 个并追加三个点。TMDB 映射不足时采用原本地化批量简洁名，再回退文件名；关闭命名时使用原文件名。命名不联网，不改变 URL、排序或伴随资源匹配；STRM 的 catalogPath 保持原始逻辑路径。目标缺失不回退相邻项。ISO／BDMV 由原 WebDAV／本地光盘服务选择 Title、MPLS 或菜单并保存独立光盘进度；目录起播维持既有列表与切季语义。AppState.initializeFilmPlayback 在创建隐藏宿主前初始化独立 film_streampath.db 与 ExternalPlayerService／LocalDiscPlaybackService／IsoPlaybackService 实例，复用原协议、缓存策略、字体服务与进程控制。普通视频及本地光盘进度首次只复制影视历史引用的旧进度，标记与记录在同一事务提交；STRM 的实际进度保存在独立影视记录。MPV 恢复目录使用 film_mpv_watch_later，ISO 使用 film_iso_catalog.json、film_iso_watch_later 与 film_iso_temp，首次只复制影视会话引用的 ISO key；迁移保留旧文件，完成标记阻止重复覆盖新进度。新媒体中心的播放／续播／控制回调直接复用 FilmLibraryShellState 的同一来源宿主。应用缓存清理、播放活动检查和字体缓存保护读取两套会话，不写入用户媒体或播放器全局配置。


`FilmMediaProbeController` 归目录库所有，每五秒读取 MPV 原解析结果的白名单快照；默认 playback 模式不打开额外媒体，源路径与当前播放条目一致后按原资源键保存，STRM 使用 catalogPath 关联逻辑条目。物理分辨率来自 demux／解码参数，外部音轨和封面不计入源轨道；DV 依明确 Profile，PQ 缺少静态元数据时仅标记 HDR (PQ)。full 模式在无播放与准备操作时串行补充未完整探测的普通视频，失败／不完整由用户重试，STRM 保持播放时探测；ISO／BDMV 仅接收播放快照，不执行独立的主标题时长计算或后台光盘解析。MediaInfo 26.05 Unicode Buffer SDK 随 CMake 固定 SHA-256 归档分发 DLL 与 BSD 许可证；独立 isolate 由应用控制 Range 和 seek，每块 256 KiB、每资源 8 MiB／32 请求／45 秒，正常远程请求串行且无固定间隔，只接受精确 206，拒绝重定向、完整响应及资源验证器变化，限流响应交由原有失败与手动重试流程处理。整体码率优先使用有效的 MediaInfo OverallBitRate，否则仅以已知文件字节数和 MediaInfo／MPV 的实测秒数，经 BitrateEstimator 计算 `大小 × 8 ÷ 时长`；快照与完整探测可复用已有探测缓存中的大小、时长和有效码率。整体码率与视频轨道码率分别保存，缺少数据时保持未知，不使用官方片长、分辨率推测或整盘大小计算光盘码率。准备播放先取消解析与请求并等待退出，应用关闭同步停止调度再释放任务与数据库。完整探测设置附流量、取回和限流警告；共享网络／存储的绝对零竞争不作为保证。技术信息存于资源 JSON，主界面只显示特殊格式、分辨率与年份，来源菜单显示实际时长、码率、体积与轨道，未知值不使用文件名推定。电影详情优先将资源中有效的实测时长折算为分钟，去重后以 ` & ` 连接；没有有效实测值时显示作品官方时长。

自定义播放列表固定 sourceId，允许混合不同作品。`film_playlists` 保存名称、来源及镜像身份；`film_playlist_items` 保存稳定 entryId、逻辑影片／固定版本引用、顺序、主动排除和最后已知展示信息；`film_playlist_scopes` 保存作品／季跟随范围及登记顺序。资源移除不级联删除成员，停用来源或缺失资源显示不可用；所有成员和顺序修改事务提交。`buildFilmVideoOrder` 共用缓存首播日期及季集排序：有日期的集数按首播日期、季集号排序，无日期项统一尾排，其中 S00 位于全部正片季之后。普通播放的切季／缺季过滤独立；默认排序不改写已保存的成员顺序或会话快照，列表生成不请求 TMDB 或探测媒体。范围补齐仅追加新增批次，主动排除具有优先权，旧界面排序提交保留后台追加的尾部条目。身份合并及固定资源映射更新引用并保留条目、顺序和版本。

`FilmPlaylistPage` 两级页面采用竖向布局，成员行使用 96×54 横图、名称、年份／季集、播放／更多及显式手柄；`ReorderableListView.builder.onReorderItem` 与 `DirectoryScrollView` 共用控制器。进入具体列表后，页头使用覆盖整个窗口宽度的纵向渐变遮罩，信息栏显示首个有封面的成员、名称、来源、条目与作品数及不可用数量，并提供「全部播放」「随机播放」「循环播放」；页头与信息栏共用渐变首色，不再绘制独立卡片、描边或阴影。页头内容和列表按 `sidebarInset` 单独内缩，返回按钮与标题通过 `leadingWidth` 和前置留白避让侧栏，不整体左移 Scaffold，使渐变覆盖到窗口左边缘。宽窗封面左边缘固定，`_IntrinsicFree` 使封面不参与 `IntrinsicHeight` 的内在尺寸测量，行高只由右侧信息列决定，16:9 `AspectRatio` 再按该高度计算封面宽度，右侧内容随封面右边缘右移；原图尺寸不会参与页头行高。中等宽度和放大文字改为上下布局。「全部播放」复用 `FilmDetailPlayButton`，沿用详情与橱窗的 44px 高度、强调色扁平表面及 1.025 倍悬停放大；两个次级按钮使用同高 `SPButton`。全部播放从首个可用条目起播；随机播放按打乱后的成员顺序建立本次会话；循环播放写入会话快照，末项自然结束后回到首个可用条目而不结束 MPV 进程，`PlaybackHistory.playlistLoop` 保存该选项供恢复会话沿用。作品、季及资源封面复用原菜单和来源选择器，选择器只展示同来源可编辑列表。`FilmLibraryShell` 的既有来源宿主调用 `BrowserPage.playFilmPlaylist`，通过 `ImplicitVideoPlan` 和原 MPV 进程链路播放；每项按真实父目录准备 STRM、字幕和音轨，共享字体按作品隔离。`PlaybackHistory` 的可空 filmPlaylistId 和 filmPlaylistEntryIds 标识固定队列快照；自定义会话关闭后直接恢复快照，列表编辑、追加、镜像刷新和删除不改写原会话。列表页新启动读取最新内容，普通目录播放遵循原设置。成员行单击不保留选中底色，双击播放；行的更多菜单与右键菜单提供「选择」进入选择模式，选择模式下单击行内任意非按钮位置切换选中，选中行沿用强调色 12% 圆角底色，底部操作条显示已选计数并提供取消选择与批量「移除成员」，批量移除先确认再逐条调用 `removePlaylistEntry`，只读镜像不提供成员选择。

播放列表外部行及内部条目封面右键菜单复用 showSPMenu，提供元数据刷新、已看完／未看完标记和加入播放列表；外部按当前列表成员操作，内部按稳定 entryId 限定单项。FilmPlaylistScope.playlist 将已有列表或所选条目接入原创建／添加对话框与事务接口，复制保留顺序、重复项及版本策略，不继承跟随范围；添加按逻辑影片去重并在末尾追加，保留目标已有位置和版本，显式加入恢复排除项。选择器限定同来源、同服务器账号及可编辑目标。刷新按成员作品 ID 去重，观看操作复用原跨版本状态与服务器同步；镜像的菜单不提供成员编辑。

视频服务器列表使用当前用户条目枚举和专用 `/Playlists/{id}/Items` 分页读取，保留远端顺序与重复成员。每个镜像完整读取后事务替换，完整枚举后才清理已删除镜像；失败及取消保留旧数据，列表级 403／404 与来源认证失败分别处理。镜像身份包含来源、服务器、用户和远端列表 ID，成员复用 server_items 与原直播放桥；复制为本地列表保留重复项，不登记跟随范围，不向服务器写回。完整数据库恢复覆盖三张新表，跨机 ZIP 的播放列表类别及独立 M3U 导入导出不在当前边界内。


### 影片特典资源分类

影视目录 schema 12 在 resources 独立保存特典状态、稳定类型、自动／人工来源、规则版本与识别依据。全局规则位于 catalog_preferences.extra_rules；扫描批次分类，旧资源后台回填，人工非特典与人工类别优先，设置保存后重算自动结果。分类仅检查已有名称，SCAN／CD 类目录排除。ISO 镜像按文件名和父目录参与特典分类，仍通过光盘入口播放。真实 BDMV 目录沿用光盘结构规则。媒体服务器仅使用已提供的真实文件名，不从生成 ID 路径推断目录。

电影默认候选仅采用可信正片，特典和未确认文件的观看状态由 film_resource_watch_state 按资源与作品隔离，既有按路径续播记录保持。电视剧类型筛选不改变 S00、TMDB 季集、版本和队列身份。自定义名称及别名使用稳定类别 ID；备份和便携元数据可保存分类规则与人工类别。

### 8.2 多协议、服务器与库管理

`FilmCatalogStore.statistics` 对启用目录内 availability=present 的资源执行单次聚合；ISO／BDMV 优先归入电影，其余按关联作品类型区分电影、已映射单集与未识别条目。电影和单集按资源条目计数，电视剧集仅对已映射单集的 work_id 去重，特别篇纳入单集；未绑定作品或缺少季集映射的视频归入其他。`FilmCatalogController.refresh` 发布同一统计快照，目录停用／启用、扫描及关联变化沿既有 store 通知刷新；翻页保留快照，不增加媒体读取或数据库迁移。文件夹影视库页顶部以共享 GlassSurface 展示四项统计，支持 4／2／1 列布局、四语言及本地化千位分隔。

作品封面第二行由共享 `FilmWorkCard` 显示年份；`catalog_preferences.show_poster_content_count` 默认关闭，开启后以 `·` 连接库内剧集季数或电影资源数。`works()` 在同一来源／目录与启用条件下聚合资源数及去重季号，不逐卡查询、不读取媒体；电影资源包含 video、STRM、ISO 和 BDMV。开关即时通知卡片，第二行保持单行省略，文字位于海报悬停变换之外；该偏好随封面偏好导出／导入，保留本机已有选择。

文件夹按网络存储、本地文件夹、媒体服务器、影视库分组。网络存储的统一添加按钮复用 WebDAV 挂载和 SMB／FTP／NFS 编辑流程，文件夹页的网络与媒体服务器添加按钮使用相同顶部位置。目录管理采用宽度受限的自适应卡片列，保留原启用开关与扫描／刮削操作；四项设置在「编辑影视目录」窗口打开后按需读取，保存时提交草稿，取消保留原配置。定时扫描选项按 rootId 保存，本地元数据／写回／只读按 sourceId 共享，原生存储的来源选项沿用连接编辑流程。管理页不读取这些设置，也不挂载对应勾选控件。编辑选项沿用首页栏目设置的 ListTile／Checkbox 结构，本地草稿即时反馈。目录启用状态保存在 catalog_preferences 的 library_enabled:<rootId>，缺省开启，与 root_enabled:<rootId> 的定时扫描选择独立；数据库 schema 为 10。展示查询在分页前排除停用目录，来源卡片、来源筛选、每日精选、合集成员与影视继续播放共用该范围；影视库播放队列只纳入启用目录，起播及切集前重新检查目录启用状态，已预取版本同样受此约束；文件浏览器直接播放沿用自身来源范围。停用目录不参加定时扫描，资源、人工匹配、收藏和观看状态保留。`MediaConnectionStore` 在独立 `media_sources.json` 中保存稳定 ID 与非敏感配置，SMB、FTP/FTPS、NFS、Jellyfin、Emby 的秘密字段通过 Windows Credential Manager 保存；WebDAV/OpenList 继续使用原档案。目录操作由 `MediaDirectorySource` 提供枚举、逻辑资源解析、受限文件读取和可选创建能力。页面依据来源能力提供操作；网络 NFO／图片写回默认关闭，显式开启且非只读才可创建缺失文件，媒体服务器始终禁止文件写回。

`NativeStorageReader` 在工作 isolate 顺序调用固定版本 libsmb2 6.2、libnfs 6.0.2、libcurl 8.22.0。SMB 支持 SMB2/3、域和账号及 URL 编码的中文子目录；操作失败且 socket 已断开时重建连接并有限重试，文件内容写入不自动重试。NFS 支持 v3/v4、UID/GID；v4 每个上下文使用独立 client name，并在挂载时查询服务器返回的 MAXREAD/MAXWRITE，读写受客户端及服务器上限共同约束。NFS 同步等待在工作线程检查原子取消标记，取消时由该线程断开并清理待完成操作，成功挂载后的轮询间隔为 100ms。FTP/FTPS 默认被动模式。FTP 优先 MLSD，仅在服务器明确返回不支持该命令时使用 Unix LIST，权限拒绝保持失败；其他 LIST 格式明确报告不支持。目录枚举保留文件大小与修改时间，数据直接来自列表，目录大小显示为 0；MLSD 时间为 UTC，Unix LIST 按 UTC 解释，精度及时区受服务器列表限制，不逐文件查询时间。FTP/FTPS 禁止自动 NFO／图片写回及原生创建，已有配置的 writeBack=true 同样受能力限制；SMB／NFS 创建使用 O_EXCL。`StorageRangeBridge` 仅绑定 loopback，以会话令牌保护 GET／HEAD／PROPFIND 与单段 Range；PROPFIND 包含文件大小和修改时间，GET 响应以可取消异步数据流绑定 HTTP 输出，客户端断连时停止继续读取该范围，已提交的一次读取允许完成；首块失败保持 502。读取分块、最多八个并发请求、取消、超时和响应反压共用原 MPV／蓝光 Bridge。普通视频、同来源 STRM、ISO／BDMV Title 和 WinFsp 原生蓝光菜单使用稳定来源及逻辑路径保存进度，不保存临时端口或令牌。FTP 不支持随机读取时失败，不整文件下载；无可靠版本的来源不复用跨会话结构缓存。支持未加密 Blu-ray 与兼容 MPV 的 HDMV／BD-J 菜单，不支持 AACS／BD+ 解密。

`JellyfinApi` 和 `EmbyApi` 使用各自的认证请求头。图片、缓存下载、直播放 Range 和外挂文字字幕使用相同的来源认证策略。MPV 通过现有回环桥访问媒体和字幕，播放使用服务端真实版本，凭据不进入媒体路径。客户侧支持直播放、续播和观看状态同步。

连接设置中的「独立影视库」和「并入主影视库」按媒体服务器连接保存，默认独立。主库在查询分页前限定文件型来源和已并入的启用服务器。独立入口限定单个连接。服务器片库来源取登录用户可访问的 Views，并以成员映射关联既有资源及路径。同一个可信 TMDB 作品可以有多个来源，作品和季集资料按来源投影，人工补丁在展示时应用。媒体中心使用所有已启用来源，影视库首页的继续播放使用当前浏览范围。

目录同步在完整读取分页后提交，完整覆盖范围才允许标缺失。SQLite WAL 保持播放读取可访问上次已提交目录，播放准备期间延后或取消目录发布。合集和播放列表单独同步，失败时保留已有镜像并报告。添加连接后启动目录同步，相关影视库可见期间定时拉取观看状态，目录到期时刷新。手动刷新服务器作品读取服务器条目。观看修改先写入按来源和账号区分的队列，用户状态读取不阻塞播放事件的提交。切换账号或服务器身份使用新的来源 ID，既有缓存和离线操作按原身份隔离。

指定扫描使用共享 `FilmDirectoryDialog` 与 `FilmScanScope(rootId,path)`，仅成功后在目标子树判定 missing，兄弟目录、失败与取消保留原状态。`AppState` 持有 `FilmScanScheduler`，生产启动入口在首屏就绪后启用，默认一天、最短六小时；启用的根串行扫描，播放或扫描忙碌时延后，多次错过只补一次，退出停止输入、取消服务器 HTTP 请求并等待在途任务完成取消提交。

全速模式使用 `FilmTaskExecutionMode.fullSpeed`，普通入口默认 `standard`。全速覆盖本地、WebDAV、SMB、FTP、NFS，媒体服务器保持原同步流程。全速模式的应用级独占状态由 AppState 管理。启动前检查播放及播放准备、扫描／刮削任务空闲。运行时禁止新播放并锁定常规的页面、键盘及窗口操作，允许显式退出。开启托盘模式时，标题栏叉号仍可收起窗口，任务继续运行。每次启动与恢复均由界面显示风险确认。任务错误先停止派发并排空在途工作，再保存暂停状态和解锁；正常完成清理任务记录。全速期间合并被遮挡目录页面的自动刷新，最终刷新保留原有展示结果。

数据库 schema 10 的 `fast_tasks`、`fast_task_roots`、`fast_task_jobs` 保存唯一未完成全速任务、参数快照、扫描 generation、目录与刮削队列。目录登记、子目录和刮削入队、完成确认属于同一事务，元数据保存与条目完成确认属于同一事务。重启保留相关 staging，未确认的在途工作退回所属轮次的待办。完整目录遍历成功才执行 missing 判定。普通及定时扫描不得抢占断点占用的根。来源身份、根路径、排除规则、语言或元数据模式变化时断点不再接受，须明确放弃后重建；任务记录不保存密码和 Token。软件关闭先停止全速派发、取消可取消请求、等待在途工作及事务并保存断点，再释放连接和数据库。暂停恢复期间远端目录应保持稳定，暂停后修改已完成目录的内容会在下一次完整扫描时收录。

`normal_scrape_jobs` 保存普通刮削待办和 matched／unmatched 结果，独立刮削通过一次 SQL 事务登记完整输入。普通与全速模式的 TMDB 连接失败或超时在当前逻辑请求上交替尝试两个固定域名，指数退避上限约 4 秒，总预算 60 秒。连接预算耗尽时暂停并保留未完成项，手动继续后重新尝试。500／502／503／504 最多尝试三次，最终请求失败的条目在输入及首轮结束后补试一次。429 使用共享 Retry-After 冷却，支持秒数和 HTTP 日期，耗尽预算时暂停并保留待办。HTTP 401／403 携带对应 TMDB 认证码时等待用户处理，缺少 TMDB 错误结构的 401／403 按连接失败处理。正常无匹配属于终态，有效 NFO 可完成当前条目。

普通刮削暂停或应用关闭保留待办，用户取消则停止新增刮削输入、等待在途提交并删除未完成项。目录扫描可独立完成。全速窗口可暂停或取消，暂停保留全速断点，取消等待全速运行结束后放弃断点。两种取消保留已确认入库的资源与匹配。影视库任务进度框显示暂停、失败或取消状态及可用操作，普通任务的扫描与刮削各有独立控制。

全速目录读取上限：本地为逻辑处理器数限制在 4～32，WebDAV 每服务器 8、全来源合计 32；原生存储每连接串行、跨连接并行。XML 解析和自然排序使用按需创建的常驻 isolate，最多为逻辑处理器数减一且至少一个。刮削准备与 TMDB 请求各最多 8 并发，实际 TMDB HTTP 请求开始间隔至少 50ms，继续遵守服务限流和认证状态；必需图片下载最多 4 并发，结束后恢复普通上限。相同元数据请求合并在途工作；NFO 优先模式保持逐项准备，同根元数据按队列顺序提交，不改变人工关联、季集和 binding_version 契约。

`FilmFileMetadata` 在独立元数据队列读取有界 NFO 和图片，支持 movie／tvshow／season／同名单集、provider ID 与可信人员关联。网络模式优先网络结果，无可用结果再读取本地；本地模式禁止自动 TMDB 请求，手动刮削保留。库内匹配先提交，再按能力创建缺少的 NFO／图片；写回错误不撤销库内结果。本地创建通过同目录暂存与不覆盖发布，网络创建沿用来源协议能力。

每日精选和合集的「查看全部」通过 `FilmFeaturedPage` 创建沉浸式子路由，入口决定初始标签；首页栏目保持独立启停与排序。`FilmFeaturedShowcase` 以作品／合集 ID 保存各自选择，复用 sectionWorks、collections 和 collectionCovers。当前作品背景铺满正文，背景通过 FilmDetailBackdrop 复用 AdaptiveFilmBackdrop 原图、预模糊补边与羽化，并选择 FilmBackdropStyle.showcase 变体；深色模式使用连续的左深右浅渐变与底部淡出；橱窗信息区的标题、元数据和简介在背景实际就绪后固定为白色，主题底色阶段使用主题文字色，不创建背景取色控制器、文字位置采样或黑白颜色过渡，按钮保持既有配色与本地边缘阴影，透明徽标保留原图颜色。信息块位于海报栏上方并靠近封面，播放／查看按钮紧随标题，元数据与简介依次排列；元数据逐项胶囊（评分、年份、类型、时长、题材、收录数量），与详情页共用 FilmInformationPill；简介正文最大宽度 620px（约 35～45 个汉字），行高 1.75，颜色为前景色 82% 透明度；标题与简介叠加 FilmFeaturedShowcase.textShadows 的两层轻微暗色阴影（0 1px 2px rgba(0,0,0,.55) 与 0 1.5px 5px rgba(0,0,0,.28)），胶囊已有磨砂底板不再叠阴影；正文省略重复栏目名称、海报栏提示与序号。海报栏贴底并整体居中，通过 FilmShelf.adaptiveLayout 共用首页的尺寸、可见数量和随窗口变化的比例计算。右上标签与查看按钮共用 FilmDetailActionSurface 及操作按钮材质，选中项使用更深的表面，左上复用 FilmDetailBackButton 及同一纵向控制器的自动隐藏行为。海报图片在固定 12px 圆角范围内裁剪，FilmPosterHoverSurface 外圆角为 14px；选中 AnimatedSlide 位于图片裁剪外，选择描边独立绘制，海报栏顶部按放大、上浮与选中偏移预留空间；海报按需构建，SerialTapGestureRecognizer 在第一次点击抬起时立即选择、第二次点击打开，键盘与右键沿用原回调，键盘左右与 Home／End 在海报区域导航；播放与详情入口共用推荐资源规则及原播放宿主，合集橱窗入口查询当前来源全部可用成员，通过同一 FilmFeaturedPage／FilmFeaturedShowcase 展示成员影片，成员列表监听原 store 变化并保留选中作品身份，不显示右上栏目切换，顶部预留和海报尺寸采用每日精选同一窗口基准，信息区与封面离底部的高度一致；其他关联入口使用 FilmRelatedPage。影片标题通过透明 FilmArtwork.logoGlyphSize 显示 metadata.logo_path（original、最大宽度 420px、固定 220px 高度），按 Alpha 有效边界水平居中、底边对齐按钮上方，以横排／竖排主文字带估算字形尺度并等比绘制，横排可见宽度至少为目标字形大小的 4.5 倍与可用宽度 75% 中的较小值，再受实际宽高上限约束；文件、解码与计算均就绪后一次显示最终位置，等待期间保留空白。布局数值按图片缓存实例、清理 revision 和 Provider 复用，最多 128 项，不额外长期持有解码帧；缺失、全透明或加载失败时显示片名，合集显示名称。自适应 Logo 大小由影视库偏好控制，默认关闭；关闭时仍按透明内容自动居中并适配可用空间，不执行目标字号缩放。简介的观看状态确认前保留尺寸并隐藏内容及语义，已看完直接显示原简介，未看完沿用原防剧透与揭示行为；嵌套详情和合集退出后恢复进入前的 chrome 状态，退出橱窗恢复首页。橱窗纵向与横向区域使用 DirectoryScrollView.hideScrollbar，隐藏外观并保留显式控制器与滚轮路由。普通橱窗横向海报栏复用影视库主页 FilmShelf 的鼠标左键拖动滚动，通过 DirectoryScrollView.mouseDrag 共用实现，触摸与触控板仍由列表自身处理；可重排的系列／关联海报栏不启用该选项，保留原拖动重排。播放和查看入口复用 FilmDetailPlayButton／FilmDetailActionButton，分别采用详情页的白色播放按钮和毛玻璃描边操作按钮。合集信息按实际内容紧凑居中；背景随机选择当前来源内的成员，优先已有 TMDB 资料的成员，多个候选等概率选择。已有背景直接显示，缺失时复用 TMDB 接口按已知 ID 或名称／年份只获取图片，不写入或刷新影片资料。主库控制器与来源视图共享按来源／合集 ID 索引的运行期缓存，每个合集只在本次软件运行中首次访问时随机选取，切换标签、合集、来源或重新打开页面均保持选择，软件重启后重新选择；进行中的图片请求复用，失败重试保留同一成员，选择变化后只丢弃过期的界面提交，合集背景资料就绪前保留当前背景；共享 AdaptiveFilmBackdrop 在文件等待与解码期间持有原已解码帧，新帧就绪后以 220ms easeOutSine 淡入，最多持有当前与上一张两张背景；首张背景就绪前使用主题底色，首张静态显示，异步过期结果不提交，页面与动画结束及时释放 ImageInfo 及监听器，海报及 Clearlogo 的原有加载与选择保持，浅色主题下 Clearlogo 复用原解码帧绘制局部细轮廓以保护可读性；窄窗及放大文字通过同一纵向控制器保留全部内容。缓存预算及数据库结构保持。

自定义合集按作品关联，TMDB 自动电影系列至少有两部可用库内成员；电影详情保存 belongs_to_collection（没有系列时为 null），联网刮削补齐缺少该字段的既有网络资料并保持人工绑定身份。服务器合集归属 sourceId，主库按服务器 ID、用户 ID 和合集条目 ID 去重，来源视图在 SQL 分页前限定成员；删除连接清理其根、资源映射、同步队列和所属合集，启动时对照配置清理已删除来源。封面优先手动、元数据、持久化随机成员。每日精选按本机日期保存最多十个作品 ID 和顺序，失效隐藏、不补抽。人员页只按可信人员 ID 查询当前库内作品；来源视图继续限定来源，返回沿用原详情和控制器状态。

首页 `FilmShelf` 作品栏目每栏最多展示 15 项，保持 `adaptiveLayout` 尺寸与 16px 间距，按需构建的横向列表复用 `DirectoryScrollView.hideScrollbar` 和同一显式控制器。仅鼠标左键按住拖动横向移动，滚轮保留外层页面纵向滚动；查看全部沿用原全量入口，演职人员列表保留完整数量及原交互，头像复用封面悬停层（1.05 倍、上浮 6px、200ms、命中区不随缩放扩大），栏目视口按上浮量与半侧放大量扩边，姓名与角色文字静止。媒体中心继续播放和最近播放共用 `FilmContinueCard`，封面以 BoxFit.cover 等比裁切铺满图片区域，未观看角标与图片共用外层卡片圆角裁剪。

类型、地区和年份为三个固定分类栏目及设置项，FilmCategoryCard 共用 320×180 横向入口、12px 圆角、分类名称与数量；三个分类栏不显示查看全部按钮，FilmShelf.maxItems: null 使全部分类可通过鼠标按住横向拖动访问，选择入口复用原海报墙 genre／country／decade 筛选，年份按年代分组。FilmCatalogStore.categories 只投影启用目录中关联作品的 ID、年份、分类和图片路径，按作品去重计数，分类封面从有图候选等概率采样，优先横图、其次海报。按来源／分类保存的运行内存选择在有效期间保持，应用重启重新抽取；没有持久化随机结果、额外媒体探测或资料刷新。homeSections 将旧分类小项按首个位置与启用并集合并为大项，明确保存的大项开关优先，其余固定栏目沿用原顺序及启停，新分类栏目默认启用。

播放入口复用 `FilmContinueCard` 与自动版本选择；无续播时剧集优先 S01E01，否则最低正季与可用集，电影选择原排序首个可用资源。标记看完复用观看状态和进度清理，下一集原位更新个人记录，保留 recordKey、排序及会话关联；活动隐式播放使用 pending 目标，末集隐藏续播。刷新按原进程身份探活，未知保持会话，确认退出才同步并释放。单集时长按资源探测缓存优先、官方值次之，扫描不新增探测。

`FilmLibraryTransfer.export` 固定在 AppPaths.dataDirectory() 返回的 stream_path_data 根目录保存 StreamPath-library-时间戳.zip，返回生成的 File；导出接口只接受合集选项。导出在同一数据目录创建独立暂存目录，结束后释放，ZIP 写入半文件后提升为最终文件；时间戳保留微秒以区分连续备份。导入预检使用系统临时目录；文件系统错误由既有本地化提示上报，不显示底层路径或连接凭据。导出带版本、SHA-256 清单及图片文件的 ZIP，排除凭据、进程、会话 URL 和普通目录缓存。预检限制类别、路径、条目、解压体积、图片与校验值，预览展示数量、匹配和来源映射；默认补缺、保留本机冲突、幂等导入。自定义合集结构导出默认关闭，仅选择结构类别才按稳定合集 ID 重建，成员按类型、名称、年份及 TMDB 消歧；仅封面偏好不重建合集。提交期间暂停扫描、元数据及同步写入，数据库快照、JSON 暂存和提交标记实现失败及启动恢复；活动播放禁止导入播放状态，WatchLater 只迁移可匹配进度，不恢复旧进程或令牌。

下拉、右键与文本选择菜单共享 `SPMenuSurface`，玻璃主题使用 BackdropFilter，实底主题使用原菜单表面与交互。防剧透默认关闭，按现有观看范围遮罩影片／单集封面和简介，同版本揭示共享当前内容，单集互不影响，标记未看恢复遮罩。Windows `IDI_APP_ICON` 与登录品牌图使用 `assets/icon/app_icon.png` 对应多尺寸透明图标。

作品关联由影视目录库 SQLite v15 持久化。自动系列使用已有 TMDB 电影合集成员，依据已确认的资源匹配读取同系列证据。手动关系以稳定作品身份保存有向语义，系列成员和指南独立编辑。系列的自动排除覆盖所有来源的成员展示，已保存指南中的位置保留。来源过滤在读取和跳转时应用，暂不可用的成员可只读展示。影片详情末尾的关联栏目排除当前影片。关联影片采用独立路由，复用橱窗的作品信息区、播放和查看操作、横向海报栏、背景阴影及切换动效。切页和首次读取关系期间显示背景轻壳，资料就绪后直接显示正文。影片详情底部关联栏目沿用详情页的海报骨架。默认选中入口影片，若详情页已解码对应背景，入场及首帧直接共用已解码图片，后续背景随选中的作品切换。完整系列和观看指南包含当前影片。展示顺序默认按发行日期排列，保存的本地顺序优先。关联橱窗底栏使用横向原生重排，整张卡片连同标题和副标题沿同一槽位移动。拖动时横向直接跟随指针，整体提起及落位采用阻尼弹簧，落位继承松手速度并限制过冲，原生组件继续负责让位和交接。单行系列标题的末尾全角右括号按半字宽做光学对齐。代理归位时同步更新可见顺序，并在 SQLite 事务中按当前系列和来源校验成员，保留当前筛选之外成员的位置。右键海报可打开关联管理并恢复发行顺序。仅有直接关联的页面按关联展示，远端只读合集不提供重排。作品关系副标题显示日期和关系类型，来源通过海报悬停提示显示。人工关系、系列成员和指南保存在本机目录数据库，影视库 ZIP 的导入导出范围沿用现有类别。

作品脉络页由 `FilmRelationCanvasPage` 与 `lib/presentation/widgets/film_relation_canvas/` 实现，入口为影视库顶部控制栏和影片详情关联作品栏的「查看关联」。页面通过 `CanvasLibrary.load` 读取活动来源内的作品、合集与系列成员，以及人工边和审核规则投影出的有效自动边。合集与系列使用行布局，独立关联与尚未关联使用网格，单一作品按合集优先只进入一行。关系通知触发图谱原位刷新。关系数据来自本地目录，播放复用原有入口。详情入口传入当前作品身份，在首帧骨架下完成选中与居中。画布沿用原型的平移边界、滚轮上下与 Shift+滚轮左右、视图切换、右侧资料面板、关系图例和封面悬停冻结；镜头使用 `FilterQuality.high` 与 16ms 指针样本延迟插值，静止时按设备像素吸附。页面路由使用 `StreamPathTransitionContent` 轻壳；数据就绪后以 `SkeletonScope` 的最小 700ms 门控，对存在封面路径的卡片，海报矩形用 `SkeletonRegion`／`CinematicSkeleton`，标题和副标题复用海报墙的 `FilmPosterLabel` 短条占位，显示 700ms 后以 240ms 渐显；文字区域只有两块，系列栏头、工具栏、面板和页面其他组件不启用骨架。画布渐变位于页面根 Stack，覆盖 `Scaffold` 和透明 `FilmSubpageAppBar`，不露出影视库的全局背景；页面头部通过 `Scaffold.appBar` 使用 `FilmSubpageAppBar`，与播放列表页共享窗口标题栏顶部预留、返回按钮、标题排版和 `sidebarInset`。搜索、脉络／全部影片切换和操作提示放在该头部标题行的右侧，与窗口控制按钮保持上下分层，不再占用正文顶部；头部不再以裸组件放入正文，避免顶部被窗口栏裁切。无入口作品时，首行初始镜头在首帧前就位于视口顶部 32px；全部影片视图的标题到卡片间距为 64px。两个视图分别记忆镜头位置：首次使用按各自默认位置显示，手动移动后切走再回来恢复上次位置；切换时先设置目标视图的边界再恢复位置，不重置为原点。从详情入口进入时仍以当前作品居中。画布按世界坐标索引挂载视口及缓冲范围内的卡片。缓存封面直接显示，新出现的冷图在面板滑入及镜头聚焦结束前使用同尺寸骨架。镜头移动由 CanvasPanController 驱动单次 Transform，视图切换按目标布局和已记录镜头位置更新。进入时把所属分区的沉浸值置 0，左侧切换栏按详情页的自动收起／悬浮规则显示，离开时恢复。资料面板播放读取作品首个可用资源并复用现有 `onOpenItem`，播放按钮右侧的「查看详情」复用 `FilmDetailActionButton` 进入 `FilmDetailPage`。季集范围声明、冲突与其他待审核候选只出现在审核界面。

作品关联发现由影视主库持有唯一调度器，来源视图共用队列。SQLite v18 的任务按数据源和类型化 TMDB 作品身份标识，各源独立保存启停、冷却、重试和进度。扫描或校正提交后投递作品身份，显式发现按作品、目录来源或全库入队。已检查和完整空结果分别设 21 天与 5 天的按需刷新期限。查看本地结果、切换窗口和应用启动不发起周期性全库刷新。可用的播放状态只作为任务调度信号。

Wikidata 使用公开电影与剧集 ID 查找映射，保留反向唯一性校验、声明等级、范围和修订。实体使用有界批量读取，遇到实体级失败按根拆分。限流和服务延迟进入源级冷却。只有完整成功且版本有效的结果更新证据，标签补齐与发现共享队列。关系声明依独立证据投影为有效边、受限成员或审核候选；人工关系、拒绝和系列排除优先。候选按稳定作品对去重，数据源筛选保留全局冲突判定。

Bangumi 由用户在作品关联设置内主动下载安装。下载匹配版本的官方归档和映射，核对大小与 SHA-256 后在后台流式构建精简索引。发现阶段只读取本机索引。无重叠的精确季集映射可自动核实唯一 TMDB 剧集身份，跨作品的关系证据供人工确认，并保留季、集区间与来源。删除数据会清除 Bangumi 索引和可重建证据，保留人工决定。关闭外部发现后，已缓存的证据仍可离线查阅。合集 ZIP 携带人工决定与指南，排除外部证据、队列和联网许可。SQLite 本机备份保留 Wikidata 缓存，排除 Bangumi 可重建缓存。原自动系列 ID 作为人工覆盖和指南的稳定引用。

### 8.3 影院加载与空状态

CinematicSkeleton／CinematicLoadingView 为图片文件、解码及图片选择器局部等待提供固定占位及 1.8 秒微光呼吸；透明徽标、错误重试及已有内容刷新沿用各自策略。切页与页面首次异步等待仅呈现真实背景，页头及正文在数据就绪后显示。ImmersiveEmptyState 用于成功加载后的空播放列表、待整理、无作品场景、影视媒体中心收藏／继续播放／最近播放页签，以及文件夹页网络存储／本地文件夹／媒体服务器页签，暗色表面为 #0F0F14／Alpha 0.35、16px 圆角、1px 白色 6% 描边及一次 sigma 16 背景模糊，文案覆盖四语言。横向 DirectoryScrollView 显式声明 Axis.horizontal，以按端点显示的最长 96px 双侧 Alpha 遮罩平滑露出实际背景，曲线为 easeInOutSine，显式控制器及滚轮职责保持，滚动条位于遮罩外；全局可见滑块宽／高固定 6px，圆角 999px，Alpha 0.15／悬停和拖动 0.30，轨道透明，隐藏模式为零厚度。

## 9. 测试与质量门槛

常规质量门槛：

```powershell
flutter analyze --no-pub
flutter test --no-pub
```

实体 MPV 门槛：

```powershell
$env:STREAMPATH_MPV_TEST_ROOT = 'C:\Users\YX\Documents\StreamPathProject\cross_version_testing\打包版本'
$env:STREAMPATH_PATH_MPV = 'D:\MPV_Player\mpv_config-2026.04.14\mpv.exe'
flutter test --no-pub test/mpv_version_compatibility_test.dart -r expanded
```

其中四个样本从测试根目录发现，第五个版本默认从系统 PATH 发现，也可设置
`STREAMPATH_PATH_MPV` 为完整路径。音频兼容门槛会实际组合 HTTP 音频、不支持 Range
的远程 LRC 与远程外挂封面，并要求五个 MPV 都自然完成两首播放列表。

普通视频外挂音轨门槛使用限速 HTTP 大型 WAV，记录请求时序和发送字节，核对视频播放、
当前音轨选择、Range Seek、切集与换表归属；另覆盖鉴权重定向、401/404、延迟、超时、
无 Range 服务及关闭取消。上述实体门槛由环境变量显式启用，常规测试中的跳过不代表验收。

重点覆盖：WebDAV 空密码、同源/跨源重定向、PROPFIND 方法保持、STRM 字节上限、
ISO 独立类型、Bridge ready/IPC、Range/Content-Range、Structure Cache 身份/损坏/未来版本/原子替换、块边界/同块合并/LRU、动态块容量、
码率窗口、合并预读、顺序补窗、seek 换窗、旧预读与前台 Range 的播放代际取消、连续
A→B→C 拖动、迟到旧连接拒绝、上下文上限、loopback 背压、ISO 总预算拆分、真实远端吞吐和 localhost 来源隔离、
一次性续播握手、ISO 缓存参数隔离、取消、
MPV 参数脱敏、单任务互斥、Title/MPLS/章节、loopback 虚拟列表、独立续播、双进程 v2 与
 旧 v1 恢复、媒体中心 ISO 三分栏、多 Title 进度、共用视频底栏、缓存清理保护和四语言界面，
OpenList 加盐 hash 和 Token 隔离、MPV 参数/Lua/watch_later/JSONL/IPC、多会话代际、
缓存策略和监控、缓存过期配置/边界/时钟回拨、音频格式/M3U8/LRC/封面/独立进度及缓存
隔离、登录首帧布局、界面配置迁移与窗口材质失败回退、玻璃层级主题与对话框模糊、旧数据
迁移、排序与滚轮，以及服务器档案稳定 ID、同 URL 跨档案隔离、凭据写入失败回滚、未来
配置版本拒绝和防覆盖、两类旧配置迁移备份/日志、个人资产来源隔离、媒体库损坏备份与
未来版本拒写、MPV 进程租约身份、OpenList 跨目标重启隔离、恢复启动快照和终止型结果、
访问型搜索、诊断深层脱敏、重复导出、SQLite 复合主键升级和非破坏性维护。

音频实体测试使用当前项目实测 MPV，实际解析 M3U8，加载 WAV 音频、LRC 字幕轨道和
外挂图片轨道，并验证自然完成 JSONL。多版本测试还覆盖远程 LRC 本地化后的故障组合，
仍由环境变量显式启用。

## 10. 构建和便携发布

Windows 构建需要 CMake 3.28 或更高版本。 `WindowsCredentialTextStore` 的读取与删除通过 `streampath_credentials.dll` 在同一次原生调用内返回状态码；该 DLL 只链接系统 Advapi32，与完整便携目录一起交付，凭据目标及 UTF-8 编码保持。原生存储依赖以固定 URL 和 SHA-256 下载，运行时 DLL 与许可证随便携版交付至程序目录和 `licenses/`；第三方开发安装目标不参与应用安装。

`tools/package.cmd` 依次运行 GUI 与 CLI 的 Windows x64 发布流程，分别读取版本和 ZIP 输出目录。
GUI 另读构建号与发布日期，调用 `build.ps1 -SkipPackage` 后按程序清单生成便携 ZIP 和更新清单。
CLI 默认采用 `cli/Cargo.toml` 里的版本，也可输入完整 SemVer，例如 `1.0.0+1`。CLI 执行 Clippy、
锁定依赖的 Release 构建及双入口版本校验，输出含共享 DLL、说明、许可和 SBOM 的 ZIP 与 SHA-256 文件。
任一流程失败后继续处理另一流程，末尾分别显示结果，任一失败时统一入口返回非零退出码。

`tools/package_setup.cmd`／`tools/package_setup.ps1` 使用 Inno Setup 6 编译安装 EXE。
`build.ps1` 默认执行 analyze 和 `flutter build windows --release`，随后校验产物。以下目标路径和覆盖约束
适用于直接调用 `build.ps1` 更新便携目录的开发流程：

- Release/Profile 必须含 `data/app.so`；
- Release/Profile 不得含 Debug `kernel_blob.bin`；
- 构建目录和目标目录不得是重解析点；
- 非空目标必须同时含已有 `streampath.exe` 和 `data/app.so` 标记；
- 目标不得位于项目目录内部，也不得是项目目录、用户目录或其祖先目录；
- 打包时 StreamPath 进程不得运行；
- 删除目标旧产物前逐项验证路径位于目标目录内。

目标目录仅替换当前构建及上次程序清单拥有的产物，保留
`使用说明.txt`、`stream_path_data/` 和非发布的用户文件。便携 ZIP 的程序清单记录 GUI 产物及同次构建的 CLI 双入口、共享库、文档、许可证、依赖清单和 SBOM。CLI 入口与共享库位于 `streampath.exe` 所在目录，其余 CLI 文件位于 `cli/`。

版本接受 `1.0` 或 `1.2.3`，规范化为三段产品版本；构建号为 1..65535。Flutter `--build-name`、
`--build-number` 与 `STREAMPATH_VERSION` 同时指定，EXE 四段数字版本构建后实际读回，
设置中的版本为 `三段版本+构建号`。发布文件分别为 `StreamPath.YYYYMMDD.V版本.portable.zip`
和 `StreamPath.YYYYMMDD.V版本.setup.exe`。打包不修改 `pubspec.yaml`。

发布工具检测 Windows 完整性标签：构建输出、便携交付目录、新建输出目录及项目 `build/releases/` 下的专用发布目录、选定 Inno 编译器／压缩 helper 和
最终 Setup 若带 Low 标签，则恢复为 Medium，保留文件内容与原 DACL；目录的标签可由子产物继承。
用户指定的已有共享输出目录保留原标签，Setup 文件仍单独检查。
该步骤不修改系统临时目录、注册表权限或安装范围。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\package_setup.ps1
.\tools\package.cmd
```

`-OutputDirectory`、`-Version`、`-BuildNumber`、`-ReleaseDate` 可用于非交互调用；安装工具还可传入
`-Compiler` 指定 `ISCC.exe`。统一入口先生成独立 CLI ZIP，并复用其中的文件生成桌面便携包。用 `-CliVersion`、`-CliOutputDirectory` 指定 CLI 版本及新建输出目录，
以 `-SkipAnalyze` 和 `-SkipCliAnalyze` 分别跳过 GUI 和 CLI 分析。直接运行 `package_cli.ps1 -OutputDirectory <目录>`
还会保留 `payload` 目录，可用于 `package_setup.ps1 -CliPayloadDirectory`。

使用 `package_cli.ps1 -IncludeMcp` 生成 Windows x64 独立 MCP ZIP，或使用 `package.ps1 -IncludeMcp` 将同一套程序并入桌面便携包。安装器从 `-CliPayloadDirectory` 中识别 MCP。MCP 可执行文件、CLI 双入口和桥接 DLL 位于程序根目录，`mcp/` 存放客户端配置、使用说明、依赖清单、许可证与 SBOM。便携 ZIP 和安装版的程序更新清单同时记录这些文件。

同次发行可使用 `package.ps1 -PrebuiltCliArchive` 复用已验证的独立包 ZIP，并将该包的 `payload` 用作安装器输入。这样独立包、便携包和安装器的 MCP、CLI 与共享 DLL 可按 SHA-256 逐项比对。
使用 `-UseExistingGuiBuild` 复用已构建的桌面 Release 时，脚本核对版本、构建号和程序文件清单。

MCP `1.0.0` 使用本地 stdio，配对 CLI `1.2.0`／API `1`，通过绝对路径调用同目录 CLI。线上写入提交给占用同一数据根的 GUI。离线独占须明确选择并确认。MCP 不占用长期数据根锁，不参与播放队列、MPV IPC 或续播状态写入。三档自主权限由用户在 GUI 或直接 CLI 设置，客户端确认或独立 Windows 窗口按同一操作摘要请求授权。
根 `analysis_options.yaml` 将 `build/**` 构建产物排除在静态分析之外，当前源码、正式测试和工具仍接受检查。
测试由开发者单独执行 `flutter test --no-pub`；构建与打包入口保留 `-SkipTest` 以兼容旧命令，该参数不影响当前流程。
共用更新清单的 GUI 便携包和安装包须使用一致的版本显示、构建号与日期。发布时把资产和生成的
`StreamPath.release.json` 一起上传同一正式 Release；GitHub tag 使用 `v1.0`、`v1.2.3` 等对应版本。
开发构建的 `streampath-release.json` 是程序文件清单，不能替代上传的 `StreamPath.release.json`。

旧版更新助手的程序路径清单没有 CLI 双入口和 `cli/`。首次迁移到附带 CLI 的便携包时，手动替换程序文件并保留原有 `stream_path_data/`。新版本的更新助手按程序清单校验和替换配套 CLI 文件。

旧版更新助手的程序路径清单没有 `streampath-mcp.exe` 与 `mcp/`。首次迁移到附带 MCP 的便携包时，解压并替换程序文件，保留数据目录。安装版运行新版 Setup 覆盖安装。含 MCP 版本的更新助手按程序清单校验和替换 MCP 文件。

安装器采用稳定 AppId、`PrivilegesRequired=lowest` 和当前用户卸载注册信息，默认路径为
`%LOCALAPPDATA%\Programs\StreamPath`；开始菜单、可选桌面入口和安装向导提供四语言。
程序旁的 `streampath-installed` 标记让 AppPaths 使用 `%LOCALAPPDATA%\StreamPath\stream_path_data`。
安装版创建数据目录失败时明确失败，避免换到另一个空数据目录；便携版保留开发路径推断及不可写回退策略。
安装器拒绝覆盖无安装标记的便携目录、非空未知目录及降级安装；卸载只处理安装文件，保留独立用户数据。

`AppUpdateService` 在 Windows Release 首帧后检查固定仓库 `Yufuxk/StreamPath-OpenList-MPV-Linker`
的最新正式 Release。元数据 schema=1，记录规范版本、构建号、平台、类型、名称、长度与 SHA-256；
只选择当前安装类型的 Windows x64 文件，校验仓库 URL、tag、资产名及 GitHub digest（存在时），
流式下载到 `%LOCALAPPDATA%\StreamPath\updates`，长度及哈希通过后允许重启更新。
更新包按内容哈希分目录保存；重新启动后仅复用长度与 SHA-256 均通过的包，损坏文件重新下载。
SHA-256 提供完整性校验，发布者信任来自固定 GitHub 仓库及 HTTPS，不代表独立代码签名。

重启更新通过现有播放探活拒绝活动／身份未知的会话及扫描、导入，等待已退出播放器的最终进度写入，
再调用原关闭流程。独立 `streampath-updater.ps1` 持有更新互斥并等待原 PID 退出，不主动终止播放器。
Windows 通过 `ProcessStartMode.normal` 在后台启动 helper，消费标准输出／错误管道并关闭标准输入；
助手提前退出时立即报告失败，就绪超时为十秒。helper 在原生窗口关闭及父进程退出后继续执行。
helper 还要求本次正常关闭准备完成的确认文件，关闭取消或失败时终止等待中的助手、释放更新互斥且不执行替换。
helper 校验解包文件与清单，快照仅涉及程序产物；安装更新同时保存卸载信息，安装器暂存模式不注册卸载项。
提交前写入并刷盘 `.streampath-update/pending.json`；失败恢复快照，启动入口在加载 Flutter 前检测中断并恢复。
更新期间原生入口阻止并发启动。数据目录、凭据、配置／数据库 schema 及播放会话格式不参与程序替换或回滚。
首次使用自动更新需要手动安装带此组件的版本；跨副本资料迁移、差分包及预发布频道不在当前范围内。

四个脚本统一以 `tools` 的父目录作为 `ProjectRoot`，启动时必须验证其中存在
`pubspec.yaml`，构建产物、默认数据目录和禁止范围都以该根目录计算。
`cleanup.ps1` 默认处理项目根的 `stream_path_data`，只枚举数据目录直属的已知运行时名称，
保留缓存学习数据，再对解析后的每个目标执行范围与
重解析点检查；配置目录不清理。脚本不得对项目根、用户目录、APPDATA 或驱动器根执行
递归删除，也不得删除旧版 `player_config.json` 或 `connection_config.json`。

## 11. 维护不变量

任何后续改动都必须保持：

1. WebDAV、缓存、OpenList 恢复失败不能阻塞基础播放。
2. 地址和用户名完整时允许用空 WebDAV 密码尝试连接。
3. 凭据不得随跨来源重定向外发，第三方 STRM 不得进入播放链。
4. 同时会话最多两个，资源、PID、进度、缓存状态和恢复状态必须隔离。
5. TS 无历史进度不得出现 `--start=0`，有进度只恢复一次。
6. MPV 属性缺失按未知降级，不得把 `buffering=100` 当作卡顿。
7. 播放完成和明确 0 秒必须清除旧正数进度；时长未知不等于播放完成。
8. 显示排序和隐藏规则不得改变稳定播放列表和字幕候选基础；关闭隐藏开关不得清空后缀列表。
9. 旧数据迁移不覆盖目标、不删除无法解析的源文件。
10. Release 便携包必须是 AOT，并保留用户数据目录。
11. 长期项目基线维护 `README.md` 和 `PROJECT.md`；跨聊天继续实施时可维护临时
    `HANDOFF.md`，协议、算法或维护边界变化仍必须同步回前两份基线文档。
12. 音频不得调用缓存策略、媒体探测、动态监控、缓存 IPC 或 OpenList 恢复；模板中
    的 MPV 缓存覆盖参数必须过滤，使用 MPV 默认缓存。
13. 音频与视频的服务、运行时、历史、SQLite、watch_later、会话资源和下边栏状态必须
    隔离；任何一侧初始化或运行故障不得阻止另一侧播放。
14. 自动过期只作用于可重建缓存；缓存学习数据永不自动过期，只能由用户主动清理。
15. 续播过期必须同时覆盖 SQLite、历史和 `watch_later`，不能留下可复活旧进度的旁路。
16. 当前目录和媒体中心搜索不得改变完整播放列表或发起递归服务器扫描；清理目录缓存只清除
    访问型搜索索引，不得删除收藏、最近目录和长期播放历史。
17. 个人媒体资产只保存匿名来源、相对路径、名称、类型、时间、播放会话标识和继续播放隐藏
     状态，不得保存密码、
     Token、URL userinfo、查询参数、签名参数或旧媒体 URL。
18. `profileId` 是目录缓存、访问型索引、个人资产和视频/音频进度的唯一档案隔离主键；
    编辑地址、用户名或显示名称不得改变它，重复 ID 必须拒绝加载。
19. 安全凭据模式的主配置不得保存密码或 Token；多凭据保存任一步失败时必须回滚已写值，
    配置迁移必须先备份再写入并记录结果，高版本配置不得被低版本覆盖。
20. 诊断导出必须在统一序列化边界递归脱敏；URL 只能保留来源与路径摘要，不得包含密码、
    Token、userinfo、查询或签名参数。
21. 数据库维护必须先通过完整性检查并生成一致性备份；播放器运行期间不得执行，任何入口
    都不得以“修复”为名删除播放进度。
22. ISO 必须保持独立媒体类型；Bridge 实现未加密 Blu-ray Title/MPLS 与 DVD Title 流式播放
    和多集业务模型。媒体中心必须使用 ISO 独立分栏，浏览页底栏只复用普通视频的会话配额与
    展示机制；不得写入视频/音频进度、普通视频字幕或 OpenList 恢复。ISO 外挂字幕使用独立节目身份（MPLS／DVD Title）绑定与会话脚本。ISO 顺序和续播只能使用自己的
    匿名索引与 watch_later；缓存只能通过 `IsoCacheCoordinator` 复用共享策略与学习核心，
    不得接入普通媒体执行控制器，也不得把 localhost 媒体流作为学习来源。
23. `iso_temp` 只有在 MPV 与 helper 身份都明确失效后才能自动删除；任一身份未知必须保留。
    不支持 Range 或远端读取失败必须明确结束，不得重试、自动重启或转入完整下载。
24. 用户配置数据（stream_path_data）必须始终保持固定的标准、格式，防止出现跨版本后用户数据无法互通
