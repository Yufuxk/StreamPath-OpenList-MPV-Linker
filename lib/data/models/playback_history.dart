import 'video_queue.dart';
import 'media_source.dart';
import 'video_playback_scope.dart';
import 'video_playlist_mode.dart';
import 'film_version.dart';
import 'media_library_item.dart';

enum PlaybackHistoryKind { video, iso }

/// 上次播放记录（跨会话持久化，供「继续播放」入口使用）。
class PlaybackHistory {
  const PlaybackHistory({
    required this.dirCrumbs,
    required this.fileName,
    required this.videoIndex,
    required this.updatedAt,
    this.sessionId = 'legacy',
    DateTime? createdAt,
    this.playlistFileNames = const [],
    this.playlistRelativePaths = const [],
    this.seasonPlaylistPath,
    this.nextSeasonRootPath,
    this.nextSeasonFileNames = const [],
    this.nextSeasonRelativePaths = const [],
    this.nextSeasonPlaylistPath,
    this.playerPid,
    this.playerExecutablePath,
    this.playerCreationTime,
    this.ipcPipeName,
    this.launchEpoch,
    this.kind = PlaybackHistoryKind.video,
    this.isoKey,
    this.isoSessionDirectoryPath,
    this.sourceId,
    this.playbackMode = PlaybackMode.legacyTitle,
    this.playbackScope = VideoPlaybackScope.directory,
    this.pendingVideoIndex,
    this.videoQueueRootPath,
    this.queueItems = const [],
    this.filmPlaylistId,
    this.filmPlaylistEntryIds = const [],
    this.crossSourcePlaylistOrder = const [],
    this.playlistLoop = false,
    this.videoPlaylistMode = VideoPlaylistMode.legacy,
    this.filmVersionContext,
    this.filmNextItem,
    this.filmBoundaryReady = false,
    this.filmBoundaryPrompted = false,
    this.filmSuccessorSessionId,
  }) : createdAt = createdAt ?? updatedAt;

  /// 稳定播放会话 ID；同一条下边栏续播时保持不变。
  final String sessionId;

  /// 上次播放视频所在目录的面包屑路径（如 `['动漫', '2024秋']`）。
  final List<String> dirCrumbs;

  /// 上次播放的视频文件名（显示用）。
  final String fileName;

  /// 视频在所在目录视频列表中的索引（0-based，恢复播放列表起点）。
  final int videoIndex;

  /// 记录时间。
  final DateTime updatedAt;

  /// 下边栏创建时间（决定垂直顺序；不会随切集改变）。
  final DateTime createdAt;

  /// 本会话逻辑列表文件名；传统模式与 MPV 列表一一对应。
  final List<String> playlistFileNames;

  /// 与 playlistFileNames 同序；缺失时沿用旧版同目录记录。
  final List<String> playlistRelativePaths;

  /// 当前季在运行中的 MPV 内对应的临时 M3U。
  final String? seasonPlaylistPath;

  /// 已准备的下一季，仅在 MPV 实际加载其首项后替换当前列表历史。
  final String? nextSeasonRootPath;
  final List<String> nextSeasonFileNames;
  final List<String> nextSeasonRelativePaths;
  final String? nextSeasonPlaylistPath;

  /// 对应外部播放器 PID；应用重启后用于恢复存活检测和定向关闭。
  final int? playerPid;

  /// 启动时读取的播放器规范化绝对路径，用于拒绝 PID 复用。
  final String? playerExecutablePath;

  /// 启动时读取的 Windows FILETIME 原始创建时间。
  final int? playerCreationTime;

  /// 对应 MPV IPC named pipe；应用重启后可重新建立定向控制。
  final String? ipcPipeName;

  /// 当前播放进程对应的磁盘工件代次。
  final String? launchEpoch;

  /// 下边栏会话类型；旧记录缺失时保持普通视频语义。
  final PlaybackHistoryKind kind;

  /// ISO 专用匿名键，用于读取 Title/MPLS 续播状态。
  final String? isoKey;

  /// 活动 ISO 会话目录；播放器退出后清空，仅用于进程同步和控制。
  final String? isoSessionDirectoryPath;

  /// 播放来源身份；旧记录为空时沿用当前 WebDAV 来源语义。
  final String? sourceId;
  final PlaybackMode playbackMode;
  final VideoPlaybackScope playbackScope;
  final int? pendingVideoIndex;
  final String? videoQueueRootPath;
  final List<VideoQueueItem> queueItems;
  final String? filmPlaylistId;
  final List<String> filmPlaylistEntryIds;
  final List<String> crossSourcePlaylistOrder;

  /// 本次会话在列表末尾回到首项继续播放。
  final bool playlistLoop;
  final VideoPlaylistMode videoPlaylistMode;
  final FilmPlaybackContext? filmVersionContext;
  final MediaLibraryItem? filmNextItem;
  final bool filmBoundaryReady, filmBoundaryPrompted;
  final String? filmSuccessorSessionId;

  PlaybackHistory copyWith({
    String? sessionId,
    List<String>? dirCrumbs,
    String? fileName,
    int? videoIndex,
    DateTime? updatedAt,
    DateTime? createdAt,
    List<String>? playlistFileNames,
    List<String>? playlistRelativePaths,
    String? seasonPlaylistPath,
    bool clearSeasonPlaylistPath = false,
    String? nextSeasonRootPath,
    bool clearNextSeason = false,
    List<String>? nextSeasonFileNames,
    List<String>? nextSeasonRelativePaths,
    String? nextSeasonPlaylistPath,
    int? playerPid,
    bool clearPlayerPid = false,
    String? playerExecutablePath,
    bool clearPlayerExecutablePath = false,
    int? playerCreationTime,
    bool clearPlayerCreationTime = false,
    String? ipcPipeName,
    bool clearIpcPipeName = false,
    String? launchEpoch,
    bool clearLaunchEpoch = false,
    PlaybackHistoryKind? kind,
    String? isoKey,
    String? isoSessionDirectoryPath,
    bool clearIsoSessionDirectoryPath = false,
    String? sourceId,
    PlaybackMode? playbackMode,
    VideoPlaybackScope? playbackScope,
    int? pendingVideoIndex,
    String? videoQueueRootPath,
    bool clearPendingVideoIndex = false,
    List<VideoQueueItem>? queueItems,
    String? filmPlaylistId,
    List<String>? filmPlaylistEntryIds,
    List<String>? crossSourcePlaylistOrder,
    bool? playlistLoop,
    VideoPlaylistMode? videoPlaylistMode,
    FilmPlaybackContext? filmVersionContext,
    MediaLibraryItem? filmNextItem,
    bool clearFilmNextItem = false,
    bool? filmBoundaryReady,
    bool? filmBoundaryPrompted,
    String? filmSuccessorSessionId,
  }) => PlaybackHistory(
    sessionId: sessionId ?? this.sessionId,
    dirCrumbs: dirCrumbs ?? this.dirCrumbs,
    fileName: fileName ?? this.fileName,
    videoIndex: videoIndex ?? this.videoIndex,
    updatedAt: updatedAt ?? this.updatedAt,
    createdAt: createdAt ?? this.createdAt,
    playlistFileNames: playlistFileNames ?? this.playlistFileNames,
    playlistRelativePaths: playlistRelativePaths ?? this.playlistRelativePaths,
    seasonPlaylistPath: clearSeasonPlaylistPath
        ? null
        : (seasonPlaylistPath ?? this.seasonPlaylistPath),
    nextSeasonRootPath: clearNextSeason
        ? null
        : (nextSeasonRootPath ?? this.nextSeasonRootPath),
    nextSeasonFileNames: clearNextSeason
        ? const []
        : (nextSeasonFileNames ?? this.nextSeasonFileNames),
    nextSeasonRelativePaths: clearNextSeason
        ? const []
        : (nextSeasonRelativePaths ?? this.nextSeasonRelativePaths),
    nextSeasonPlaylistPath: clearNextSeason
        ? null
        : (nextSeasonPlaylistPath ?? this.nextSeasonPlaylistPath),
    playerPid: clearPlayerPid ? null : (playerPid ?? this.playerPid),
    playerExecutablePath: clearPlayerPid || clearPlayerExecutablePath
        ? null
        : (playerExecutablePath ?? this.playerExecutablePath),
    playerCreationTime: clearPlayerPid || clearPlayerCreationTime
        ? null
        : (playerCreationTime ?? this.playerCreationTime),
    ipcPipeName: clearIpcPipeName ? null : (ipcPipeName ?? this.ipcPipeName),
    launchEpoch: clearLaunchEpoch ? null : (launchEpoch ?? this.launchEpoch),
    kind: kind ?? this.kind,
    isoKey: isoKey ?? this.isoKey,
    isoSessionDirectoryPath: clearIsoSessionDirectoryPath
        ? null
        : (isoSessionDirectoryPath ?? this.isoSessionDirectoryPath),
    sourceId: sourceId ?? this.sourceId,
    playbackMode: playbackMode ?? this.playbackMode,
    playbackScope: playbackScope ?? this.playbackScope,
    pendingVideoIndex: clearPendingVideoIndex
        ? null
        : pendingVideoIndex ?? this.pendingVideoIndex,
    videoQueueRootPath: videoQueueRootPath ?? this.videoQueueRootPath,
    queueItems: queueItems ?? this.queueItems,
    filmPlaylistId: filmPlaylistId ?? this.filmPlaylistId,
    filmPlaylistEntryIds: filmPlaylistEntryIds ?? this.filmPlaylistEntryIds,
    crossSourcePlaylistOrder:
        crossSourcePlaylistOrder ?? this.crossSourcePlaylistOrder,
    playlistLoop: playlistLoop ?? this.playlistLoop,
    videoPlaylistMode: videoPlaylistMode ?? this.videoPlaylistMode,
    filmVersionContext: filmVersionContext ?? this.filmVersionContext,
    filmNextItem: clearFilmNextItem ? null : filmNextItem ?? this.filmNextItem,
    filmBoundaryReady: filmBoundaryReady ?? this.filmBoundaryReady,
    filmBoundaryPrompted: filmBoundaryPrompted ?? this.filmBoundaryPrompted,
    filmSuccessorSessionId:
        filmSuccessorSessionId ?? this.filmSuccessorSessionId,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'sessionId': sessionId,
    if (filmVersionContext != null)
      'filmVersionContext': filmVersionContext!.toJson(),
    if (filmNextItem != null) 'filmNextItem': filmNextItem!.toJson(),
    if (filmBoundaryReady) 'filmBoundaryReady': true,
    if (filmBoundaryPrompted) 'filmBoundaryPrompted': true,
    if (filmSuccessorSessionId != null)
      'filmSuccessorSessionId': filmSuccessorSessionId,
    if (filmPlaylistId != null) 'filmPlaylistId': filmPlaylistId,
    if (filmPlaylistEntryIds.isNotEmpty)
      'filmPlaylistEntryIds': filmPlaylistEntryIds,
    if (crossSourcePlaylistOrder.isNotEmpty)
      'crossSourcePlaylistOrder': crossSourcePlaylistOrder,
    if (playlistLoop) 'playlistLoop': true,
    'playbackScope': playbackScope.name,
    'videoPlaylistMode': videoPlaylistMode.name,
    if (videoQueueRootPath != null) 'videoQueueRootPath': videoQueueRootPath,
    if (pendingVideoIndex != null) 'pendingVideoIndex': pendingVideoIndex,
    if (queueItems.isNotEmpty)
      'queueItems': queueItems.map((i) => i.toJson()).toList(),
    'dirCrumbs': dirCrumbs,
    'fileName': fileName,
    'videoIndex': videoIndex,
    'updatedAt': updatedAt.millisecondsSinceEpoch,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'playlistFileNames': playlistFileNames,
    if (playlistRelativePaths.isNotEmpty)
      'playlistRelativePaths': playlistRelativePaths,
    if (seasonPlaylistPath != null) 'seasonPlaylistPath': seasonPlaylistPath,
    if (nextSeasonRootPath != null) 'nextSeasonRootPath': nextSeasonRootPath,
    if (nextSeasonFileNames.isNotEmpty)
      'nextSeasonFileNames': nextSeasonFileNames,
    if (nextSeasonRelativePaths.isNotEmpty)
      'nextSeasonRelativePaths': nextSeasonRelativePaths,
    if (nextSeasonPlaylistPath != null)
      'nextSeasonPlaylistPath': nextSeasonPlaylistPath,
    'playerPid': playerPid,
    'playerExecutablePath': playerExecutablePath,
    'playerCreationTime': playerCreationTime,
    'ipcPipeName': ipcPipeName,
    'launchEpoch': launchEpoch,
    if (kind != PlaybackHistoryKind.video) 'kind': kind.name,
    if (isoKey != null) 'isoKey': isoKey,
    if (playbackMode != PlaybackMode.legacyTitle)
      'playbackMode': playbackMode.name,
    if (isoSessionDirectoryPath != null)
      'isoSessionDirectoryPath': isoSessionDirectoryPath,
    if (sourceId != null) 'sourceId': sourceId,
  };

  factory PlaybackHistory.fromJson(
    Map<String, dynamic> json,
  ) => PlaybackHistory(
    filmBoundaryReady: json['filmBoundaryReady'] == true,
    filmBoundaryPrompted: json['filmBoundaryPrompted'] == true,
    filmSuccessorSessionId: json['filmSuccessorSessionId'] as String?,
    filmVersionContext: json['filmVersionContext'] == null
        ? null
        : FilmPlaybackContext.fromJson(
            (json['filmVersionContext'] as Map).cast<String, dynamic>(),
          ),
    filmNextItem: json['filmNextItem'] == null
        ? null
        : MediaLibraryItem.fromJson(
            (json['filmNextItem'] as Map).cast<String, dynamic>(),
          ),
    filmPlaylistId: json['filmPlaylistId'] as String?,
    filmPlaylistEntryIds: (json['filmPlaylistEntryIds'] as List? ?? [])
        .cast<String>(),
    crossSourcePlaylistOrder: (json['crossSourcePlaylistOrder'] as List? ?? [])
        .cast<String>(),
    playlistLoop: json['playlistLoop'] == true,
    videoQueueRootPath: json['videoQueueRootPath'] as String?,
    pendingVideoIndex: json['pendingVideoIndex'] as int?,
    queueItems: (json['queueItems'] as List? ?? [])
        .map((i) => VideoQueueItem.fromJson(i as Map<String, dynamic>))
        .toList(),
    videoPlaylistMode: json['videoPlaylistMode'] == null
        ? VideoPlaylistMode.legacy
        : VideoPlaylistMode.fromJson(json['videoPlaylistMode']),
    sessionId: (json['sessionId'] as String?) ?? 'legacy',
    dirCrumbs:
        (json['dirCrumbs'] as List?)?.whereType<String>().toList() ?? const [],
    fileName: (json['fileName'] as String?) ?? '',
    videoIndex: (json['videoIndex'] as num?)?.toInt() ?? 0,
    updatedAt: json['updatedAt'] == null
        ? DateTime.fromMillisecondsSinceEpoch(0)
        : DateTime.fromMillisecondsSinceEpoch(json['updatedAt'] as int),
    createdAt: json['createdAt'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(json['createdAt'] as int),
    playlistFileNames:
        (json['playlistFileNames'] as List?)?.whereType<String>().toList() ??
        const [],
    playlistRelativePaths:
        (json['playlistRelativePaths'] as List?)
            ?.whereType<String>()
            .toList() ??
        const [],
    seasonPlaylistPath: json['seasonPlaylistPath'] as String?,
    nextSeasonRootPath: json['nextSeasonRootPath'] as String?,
    nextSeasonFileNames:
        (json['nextSeasonFileNames'] as List?)?.whereType<String>().toList() ??
        const [],
    nextSeasonRelativePaths:
        (json['nextSeasonRelativePaths'] as List?)
            ?.whereType<String>()
            .toList() ??
        const [],
    nextSeasonPlaylistPath: json['nextSeasonPlaylistPath'] as String?,
    playerPid: (json['playerPid'] as num?)?.toInt(),
    playerExecutablePath: json['playerExecutablePath'] as String?,
    playerCreationTime: (json['playerCreationTime'] as num?)?.toInt(),
    ipcPipeName: json['ipcPipeName'] as String?,
    launchEpoch: json['launchEpoch'] as String?,
    kind:
        PlaybackHistoryKind.values
            .where((kind) => kind.name == json['kind'])
            .firstOrNull ??
        PlaybackHistoryKind.video,
    isoKey: json['isoKey'] as String?,
    isoSessionDirectoryPath: json['isoSessionDirectoryPath'] as String?,
    sourceId: json['sourceId'] as String?,
    playbackMode: PlaybackModeJson.fromJson(json['playbackMode']),
    playbackScope: parseVideoPlaybackScope(json['playbackScope']),
  );
}
