/// 外部播放器配置模型（JSON 持久化，见 [ConfigManager]）。
library;

import 'package:path/path.dart' as p;

import '../../core/constants.dart';
import '../../core/utils/extension_filter.dart';
import '../../core/utils/file_sort.dart';
import 'playback_media_info.dart';
import 'disc_title_selection_policy.dart';
import 'special_playlist_mode.dart';
import 'episode_network_failure_mode.dart';
import 'video_playlist_mode.dart';
import 'video_window_mode.dart';
import 'mpv_menu_shortcuts.dart';
import 'mpv_scheme.dart';

///
/// `args` 为启动参数模板列表，每项支持占位符：
/// - `{url}`     视频流地址（必填，模板缺失时自动追加到末尾）；
/// - `{subfile}` 匹配到的字幕地址（无字幕时该参数项被移除）；
/// - `{start}`   续播秒数（无进度时该参数项被移除）。
///
/// 四个 `argInjection*` 开关决定固定的附加参数行是否注入，见 [argsFor]。
///
/// 示例 JSON：
/// ```json
/// {
///   "name": "mpv",
///   "executable": "mpv",
///   "args": ["--sub-file={subfile}", "{url}", "--start={start}"],
///   "subtitleInjectionEnabled": true,
///   "subtitleAutoSelectEnabled": true,
///   "resumeEnabled": true,
///   "hiddenExtensionsEnabled": true,
///   "hiddenExtensions": [".ass"],
///   "playerStartupTimeoutSeconds": 60
/// }
/// ```
class PlayerConfig {
  static const defaultAudioLyricsFontFamily = 'Arial';
  static const defaultAudioLyricsOutlineWidth = 2.0;
  static const maxAudioLyricsOutlineWidth = 8.0;
  static const defaultAudioLyricsTransparency = 0.0;

  /// 隐式播放列表单次注入的集数上限（含当前集）。
  static const defaultImplicitPlaylistWindowSize = 2;
  static const minImplicitPlaylistWindowSize = 2;
  static const maxImplicitPlaylistWindowSize = 10;

  const PlayerConfig({
    required this.name,
    required this.executable,
    this.args = const [],
    this.videoWindowMode = VideoWindowMode.external,
    this.mpvMenuShortcuts,
    this.mpvSchemes = const MpvSchemeSettings.empty(),
    this.argInjectionAllEnabled = true,
    this.argInjectionAnimeEnabled = false,
    this.argInjectionMovieEnabled = false,
    this.argInjectionSeriesEnabled = false,
    bool subtitleInjectionEnabled = true,
    bool subtitleAutoSelectEnabled = true,
    this.audioDynamicLyricsEnabled = true,
    this.audioLyricsFontFamily = defaultAudioLyricsFontFamily,
    this.audioLyricsOutlineWidth = defaultAudioLyricsOutlineWidth,
    this.audioLyricsTransparency = defaultAudioLyricsTransparency,
    bool? subtitleEnabled,
    this.resumeEnabled = true,
    this.menuProgressSharingEnabled = false,
    this.specialPlaylistMode = SpecialPlaylistMode.ovaOnly,
    this.scanSpecialChildFolders = true,
    this.scanSpecialSiblingFolders = false,
    this.sharePlaylistFonts = false,
    this.webDavFontCacheEnabled = true,
    this.externalAudioInjectionEnabled = true,
    this.videoPlaylistMode = VideoPlaylistMode.implicit,
    this.episodeNetworkFailureMode = EpisodeNetworkFailureMode.stop,
    this.videoPlaylistSimpleNaming = true,
    this.discTitleSelectionPolicy = DiscTitleSelectionPolicy.full,
    this.videoPlaylistInsertDecimalEpisodes = false,
    this.implicitPlaylistWindowSize = defaultImplicitPlaylistWindowSize,
    this.autoSeasonTransitionEnabled = true,
    this.allowSeasonGap = false,
    this.hiddenExtensionsEnabled = true,
    this.hiddenExtensions = const [],
    this.defaultSortMode = FileSortMode.name,
    this.defaultSortDirection = FileSortDirection.ascending,
    this.playerStartupTimeoutSeconds =
        AppConstants.defaultPlayerStartupTimeoutSeconds,
  }) : subtitleInjectionEnabled = subtitleEnabled ?? subtitleInjectionEnabled,
       subtitleAutoSelectEnabled =
           (subtitleEnabled ?? subtitleInjectionEnabled) &&
           (subtitleEnabled ?? subtitleAutoSelectEnabled);

  /// 播放器显示名。
  final String name;

  /// 可执行文件路径（绝对路径或 PATH 中的命令名，如 `mpv`）。
  final String executable;

  /// 启动参数模板列表（每项一行，可含占位符）。
  final List<String> args;

  /// 视频窗口展示方式；缺省保持独立播放器。
  final VideoWindowMode videoWindowMode;
  final MpvMenuShortcuts? mpvMenuShortcuts;
  final MpvSchemeSettings mpvSchemes;

  bool get isMpv => p.basename(executable.trim()).toLowerCase().contains('mpv');

  bool get needsMpvSchemeCategory =>
      isMpv && mpvSchemes.automatic && mpvSchemes.categoryIds.isNotEmpty;

  bool get hasMpvSchemeSelection =>
      isMpv && (mpvSchemes.manualId != null || needsMpvSchemeCategory);

  /// 每次播放都注入固定的附加参数行，不判断影片类型与元数据。
  final bool argInjectionAllEnabled;

  /// 影片元数据包含动画类型时注入固定的附加参数行。
  final bool argInjectionAnimeEnabled;

  /// 影片元数据为电影时注入固定的附加参数行。
  final bool argInjectionMovieEnabled;

  /// 影片元数据为剧集时注入固定的附加参数行。
  final bool argInjectionSeriesEnabled;

  /// 是否自动匹配并注入同级目录外挂字幕与音频 LRC。
  final bool subtitleInjectionEnabled;

  /// 是否在注入后自动选择外挂字幕或音频 LRC。
  ///
  /// 只有 [subtitleInjectionEnabled] 开启时才生效；关闭时保留 MPV
  /// 在注入前已选择的内封字幕或无字幕状态。
  final bool subtitleAutoSelectEnabled;

  /// 音频会话将同名 LRC 转为 MPV 内显示的动态 ASS 歌词。
  final bool audioDynamicLyricsEnabled;

  final String audioLyricsFontFamily;
  final double audioLyricsOutlineWidth;
  final double audioLyricsTransparency;

  /// 旧代码兼容访问器；旧总开关语义等于“注入并自动选择”。
  @Deprecated('请分别使用 subtitleInjectionEnabled 与 subtitleAutoSelectEnabled')
  bool get subtitleEnabled =>
      subtitleInjectionEnabled && subtitleAutoSelectEnabled;

  /// 是否为视频或音频应用续播位置。
  final bool resumeEnabled;

  /// 菜单播放记录正片进度，供 WebDAV Title/MPLS 模式使用。
  final bool menuProgressSharingEnabled;

  final SpecialPlaylistMode specialPlaylistMode;
  final bool scanSpecialChildFolders;
  final bool scanSpecialSiblingFolders;
  final bool sharePlaylistFonts;
  final bool webDavFontCacheEnabled;
  final bool externalAudioInjectionEnabled;
  final VideoPlaylistMode videoPlaylistMode;
  final EpisodeNetworkFailureMode episodeNetworkFailureMode;
  final bool videoPlaylistSimpleNaming;
  final DiscTitleSelectionPolicy discTitleSelectionPolicy;
  final bool videoPlaylistInsertDecimalEpisodes;

  /// 隐式播放列表单次注入的集数上限，含当前集；范围 2～10。
  final int implicitPlaylistWindowSize;
  final bool autoSeasonTransitionEnabled;
  final bool allowSeasonGap;

  /// 是否在文件浏览页应用 [hiddenExtensions]。
  final bool hiddenExtensionsEnabled;

  /// 文件浏览页隐藏的后缀（规范化：小写、含点，如 `['.ass']`）。
  ///
  /// 仅 UI 层隐藏：软件后台仍持有完整文件引用，字幕自动匹配、
  /// 播放列表切集等均不受影响（隐藏 .ass 不妨碍外挂字幕加载）。
  final List<String> hiddenExtensions;

  /// 文件浏览页启动时使用的默认排序方式。
  final FileSortMode defaultSortMode;

  /// 文件浏览页启动时使用的默认排序顺序。
  final FileSortDirection defaultSortDirection;

  /// 新启动的 MPV 等待首个有效播放状态的最长时间（秒）。
  final int playerStartupTimeoutSeconds;

  /// 模板中是否包含字幕占位符。
  bool get hasSubtitlePlaceholder => args.any((a) => a.contains('{subfile}'));

  /// 模板中是否包含续播占位符。
  bool get hasStartPlaceholder => args.any((a) => a.contains('{start}'));

  /// 本次启动实际注入的参数模板。
  ///
  /// 分类未命中时只保留含 `{url}`／`{subfile}`／`{start}` 的行：它们承载
  /// 播放地址、外挂字幕与单集续播，移除会让播放器播放失败。
  List<String> argsFor(PlaybackMediaInfo? info) {
    if (argInjectionAllEnabled || _matchesCategory(info)) return args;
    return [
      for (final template in args)
        if (_hasPlaybackPlaceholder(template)) template,
    ];
  }

  bool _matchesCategory(PlaybackMediaInfo? info) {
    if (info == null) return false;
    return (!info.isSeries && argInjectionMovieEnabled) ||
        (info.isSeries && argInjectionSeriesEnabled) ||
        (info.isAnime && argInjectionAnimeEnabled);
  }

  static bool _hasPlaybackPlaceholder(String template) =>
      template.contains('{url}') ||
      template.contains('{subfile}') ||
      template.contains('{start}');

  /// 内置默认配置：mpv（走系统 PATH，无需绝对路径）。
  static PlayerConfig defaultMpv() => const PlayerConfig(
    name: 'mpv',
    executable: 'mpv',
    args: ['--sub-file={subfile}', '{url}', '--start={start}'],
    subtitleInjectionEnabled: true,
    subtitleAutoSelectEnabled: true,
    resumeEnabled: true,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'executable': executable,
    'args': args,
    'videoWindowMode': videoWindowMode.name,
    if (mpvMenuShortcuts != null)
      'mpvMenuShortcuts': mpvMenuShortcuts!.toJson(),
    if (!mpvSchemes.isEmpty) 'mpvSchemes': mpvSchemes.toJson(),
    'argInjectionAllEnabled': argInjectionAllEnabled,
    'argInjectionAnimeEnabled': argInjectionAnimeEnabled,
    'argInjectionMovieEnabled': argInjectionMovieEnabled,
    'argInjectionSeriesEnabled': argInjectionSeriesEnabled,
    'subtitleInjectionEnabled': subtitleInjectionEnabled,
    'subtitleAutoSelectEnabled': subtitleAutoSelectEnabled,
    'audioDynamicLyricsEnabled': audioDynamicLyricsEnabled,
    'audioLyricsFontFamily': audioLyricsFontFamily,
    'audioLyricsOutlineWidth': audioLyricsOutlineWidth,
    'audioLyricsTransparency': audioLyricsTransparency,
    'resumeEnabled': resumeEnabled,
    'menuProgressSharingEnabled': menuProgressSharingEnabled,
    'specialPlaylistMode': specialPlaylistMode.name,
    'scanSpecialChildFolders': scanSpecialChildFolders,
    'scanSpecialSiblingFolders': scanSpecialSiblingFolders,
    'sharePlaylistFonts': sharePlaylistFonts,
    'webDavFontCacheEnabled': webDavFontCacheEnabled,
    'externalAudioInjectionEnabled': externalAudioInjectionEnabled,
    'videoPlaylistMode': videoPlaylistMode.name,
    'episodeNetworkFailureMode': episodeNetworkFailureMode.name,
    'videoPlaylistSimpleNaming': videoPlaylistSimpleNaming,
    'discTitleSelectionPolicy': discTitleSelectionPolicy.name,
    'videoPlaylistInsertDecimalEpisodes': videoPlaylistInsertDecimalEpisodes,
    'implicitPlaylistWindowSize': implicitPlaylistWindowSize,
    'autoSeasonTransitionEnabled': autoSeasonTransitionEnabled,
    'allowSeasonGap': allowSeasonGap,
    'hiddenExtensionsEnabled': hiddenExtensionsEnabled,
    'hiddenExtensions': hiddenExtensions,
    'defaultSortMode': defaultSortMode.jsonValue,
    'defaultSortDirection': defaultSortDirection.jsonValue,
    'playerStartupTimeoutSeconds': playerStartupTimeoutSeconds,
  };

  factory PlayerConfig.fromJson(Map<String, dynamic> json) {
    final legacyEnabled = json['subtitleEnabled'] as bool?;
    final injectionEnabled =
        (json['subtitleInjectionEnabled'] as bool?) ?? legacyEnabled ?? true;
    final autoSelectEnabled =
        injectionEnabled &&
        ((json['subtitleAutoSelectEnabled'] as bool?) ?? legacyEnabled ?? true);
    return PlayerConfig(
      videoWindowMode: VideoWindowMode.fromJson(json['videoWindowMode']),
      mpvMenuShortcuts: json['mpvMenuShortcuts'] is Map<String, dynamic>
          ? MpvMenuShortcuts.fromJson(
              json['mpvMenuShortcuts'] as Map<String, dynamic>,
            )
          : null,
      name: (json['name'] as String?) ?? '播放器',
      mpvSchemes: MpvSchemeSettings.fromJson(json['mpvSchemes']),
      executable: (json['executable'] as String?) ?? '',
      args: (json['args'] as List?)?.whereType<String>().toList() ?? const [],
      argInjectionAllEnabled: (json['argInjectionAllEnabled'] as bool?) ?? true,
      argInjectionAnimeEnabled:
          (json['argInjectionAnimeEnabled'] as bool?) ?? false,
      argInjectionMovieEnabled:
          (json['argInjectionMovieEnabled'] as bool?) ?? false,
      argInjectionSeriesEnabled:
          (json['argInjectionSeriesEnabled'] as bool?) ?? false,
      subtitleInjectionEnabled: injectionEnabled,
      subtitleAutoSelectEnabled: autoSelectEnabled,
      audioDynamicLyricsEnabled:
          (json['audioDynamicLyricsEnabled'] as bool?) ?? true,
      audioLyricsFontFamily:
          (json['audioLyricsFontFamily'] as String?) ??
          defaultAudioLyricsFontFamily,
      audioLyricsOutlineWidth:
          ((json['audioLyricsOutlineWidth'] as num?)?.toDouble() ??
                  defaultAudioLyricsOutlineWidth)
              .clamp(0.0, maxAudioLyricsOutlineWidth),
      audioLyricsTransparency:
          ((json['audioLyricsTransparency'] as num?)?.toDouble() ??
                  defaultAudioLyricsTransparency)
              .clamp(0.0, 1.0),
      resumeEnabled: (json['resumeEnabled'] as bool?) ?? true,
      menuProgressSharingEnabled:
          (json['menuProgressSharingEnabled'] as bool?) ?? false,
      specialPlaylistMode: SpecialPlaylistMode.fromJson(
        json['specialPlaylistMode'],
      ),
      scanSpecialChildFolders:
          (json['scanSpecialChildFolders'] as bool?) ?? true,
      scanSpecialSiblingFolders:
          (json['scanSpecialSiblingFolders'] as bool?) ?? false,
      sharePlaylistFonts: (json['sharePlaylistFonts'] as bool?) ?? false,
      webDavFontCacheEnabled: (json['webDavFontCacheEnabled'] as bool?) ?? true,
      externalAudioInjectionEnabled:
          (json['externalAudioInjectionEnabled'] as bool?) ?? true,
      videoPlaylistMode: VideoPlaylistMode.fromJson(json['videoPlaylistMode']),
      episodeNetworkFailureMode: EpisodeNetworkFailureMode.fromJson(
        json['episodeNetworkFailureMode'],
      ),
      videoPlaylistSimpleNaming:
          (json['videoPlaylistSimpleNaming'] as bool?) ?? true,
      discTitleSelectionPolicy: DiscTitleSelectionPolicy.fromJson(
        json['discTitleSelectionPolicy'],
      ),
      videoPlaylistInsertDecimalEpisodes:
          (json['videoPlaylistInsertDecimalEpisodes'] as bool?) ?? false,
      implicitPlaylistWindowSize: implicitPlaylistWindowSizeFromJson(
        json['implicitPlaylistWindowSize'],
      ),
      autoSeasonTransitionEnabled:
          (json['autoSeasonTransitionEnabled'] as bool?) ?? true,
      allowSeasonGap: (json['allowSeasonGap'] as bool?) ?? false,
      hiddenExtensionsEnabled:
          (json['hiddenExtensionsEnabled'] as bool?) ?? true,
      hiddenExtensions:
          (json['hiddenExtensions'] as List?)
              ?.whereType<String>()
              .map(normalizeExtension)
              .whereType<String>()
              .toList() ??
          const [],
      defaultSortMode: fileSortModeFromJson(json['defaultSortMode']),
      defaultSortDirection: fileSortDirectionFromJson(
        json['defaultSortDirection'],
      ),
      playerStartupTimeoutSeconds: playerStartupTimeoutSecondsFromJson(
        json['playerStartupTimeoutSeconds'],
      ),
    );
  }
}

/// 读取用户可手工编辑的启动等待秒数，并限制在安全范围内。
int playerStartupTimeoutSecondsFromJson(Object? value) {
  final parsed = value is num
      ? value.toInt()
      : int.tryParse(value?.toString().trim() ?? '');
  return (parsed ?? AppConstants.defaultPlayerStartupTimeoutSeconds)
      .clamp(
        AppConstants.minPlayerStartupTimeoutSeconds,
        AppConstants.maxPlayerStartupTimeoutSeconds,
      )
      .toInt();
}

/// 读取隐式播放列表注入上限，并限制在允许范围内。
int implicitPlaylistWindowSizeFromJson(Object? value) {
  final parsed = value is num
      ? value.toInt()
      : int.tryParse(value?.toString().trim() ?? '');
  return (parsed ?? PlayerConfig.defaultImplicitPlaylistWindowSize)
      .clamp(
        PlayerConfig.minImplicitPlaylistWindowSize,
        PlayerConfig.maxImplicitPlaylistWindowSize,
      )
      .toInt();
}
