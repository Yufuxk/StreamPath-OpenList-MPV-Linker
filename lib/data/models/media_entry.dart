import 'package:path/path.dart' as p;

import 'playback_media_entry.dart';
import 'external_audio_track.dart';
import 'subtitle_item.dart';
import 'web_dav_file.dart';

/// 播放列表条目：视频、匹配的外挂字幕与音轨、显示标题。
class MediaEntry implements PlaybackMediaEntry, PlaybackProgressTarget {
  static const deferredVideoScheme = 'streampath-video';

  const MediaEntry({
    required this.url,
    this.title,
    this.catalogPath,
    this.subtitle,
    this.externalAudioTracks = const [],
    this.progressTarget,
    this.webDavFile,
  });

  /// 视频流地址（干净 URL，认证由服务注入）。
  @override
  final String url;

  bool get needsVideoSource => url.startsWith('$deferredVideoScheme://');

  bool get usesCachedFile => progressTarget != null && p.isAbsolute(url);

  /// 与传输地址不同的稳定播放进度身份。
  @override
  final String? progressTarget;

  /// 显示标题（文件名或本地化简洁名）；null 时由播放器层回退到 URL 末段文件名。
  final String? title;

  /// 来源内的原始逻辑路径；STRM 解析后的 URL 仍关联该条目。
  final String? catalogPath;

  /// 该视频的字幕（可为 null）。
  final SubtitleItem? subtitle;

  final List<ExternalAudioTrack> externalAudioTracks;

  /// 与 [url] 指向同一资源的原始 WebDAV 目录项，供起播缓存策略复用。
  final WebDavFile? webDavFile;
}
