import 'package:path/path.dart' as p;

import '../../core/utils/file_sort.dart';
import '../../core/utils/url_utils.dart';
import '../../data/models/external_audio_track.dart';
import '../../data/models/media_directory_entry.dart';
import '../../data/models/media_source.dart';
import 'native_storage_source.dart';

/// 仅从视频或 STRM 的完整同级目录中发现音轨，不读取音频内容。
class ExternalAudioMatcher {
  const ExternalAudioMatcher();

  List<MediaDirectoryEntry> localCandidatesFor(
    MediaDirectoryEntry video,
    List<MediaDirectoryEntry> siblings,
  ) {
    final parent = p.posix.dirname(video.relativePath);
    final stem = p.basenameWithoutExtension(video.name).toLowerCase();
    final paths = <String>{};
    return siblings
        .where(
          (file) =>
              _matches(stem, MediaSourceKind.local, file) &&
              p.posix.dirname(file.relativePath) == parent &&
              paths.add(file.entryKey),
        )
        .toList()
      ..sort((a, b) => naturalCompare(a.name, b.name));
  }

  List<ExternalAudioTrack> matchFor(
    MediaDirectoryEntry video,
    List<MediaDirectoryEntry> siblings, {
    required String baseUrl,
    List<ExternalAudioTrack> cachedTracks = const [],
  }) {
    final kind = video.sourceKind;
    // WebDAV 的 StorageMediaEntry 来自离线目录快照。
    if (!kind.isNativeStorage &&
        (kind != MediaSourceKind.webdav || video is StorageMediaEntry)) {
      return cachedTracks;
    }
    final videoUrl = resolveHref(baseUrl, video.entryKey);
    if (!isSameOrigin(baseUrl, videoUrl)) return cachedTracks;
    final videoUri = Uri.parse(videoUrl);
    if (kind.isNativeStorage &&
        !videoUri.path.startsWith(Uri.parse(baseUrl).path)) {
      return cachedTracks;
    }
    final parent = videoUri.pathSegments;
    final stem = p.basenameWithoutExtension(video.name).toLowerCase();
    final matches = <ExternalAudioTrack>[...cachedTracks];
    final cachedNames = {for (final track in cachedTracks) track.name};
    final urls = {for (final track in cachedTracks) track.url};
    for (final file in siblings) {
      if (!_matches(stem, kind, file) ||
          (kind == MediaSourceKind.webdav && file is StorageMediaEntry) ||
          cachedNames.contains(file.name)) {
        continue;
      }
      final url = resolveHref(baseUrl, file.entryKey);
      if (!isSameOrigin(baseUrl, url)) continue;
      final segments = Uri.parse(url).pathSegments;
      if (segments.length != parent.length) continue;
      var sameParent = true;
      for (var i = 0; i < parent.length - 1; i++) {
        if (parent[i] != segments[i]) {
          sameParent = false;
          break;
        }
      }
      if (sameParent && urls.add(url)) {
        matches.add(ExternalAudioTrack(name: file.name, url: url));
      }
    }
    matches.sort((a, b) {
      final byName = naturalCompare(a.name, b.name);
      return byName != 0 ? byName : a.url.compareTo(b.url);
    });
    return matches;
  }

  static bool _matches(
    String stem,
    MediaSourceKind kind,
    MediaDirectoryEntry file,
  ) {
    if (file.sourceKind != kind || file.isDirectory || !file.isAudio) {
      return false;
    }
    final audioStem = p.basenameWithoutExtension(file.name).toLowerCase();
    return audioStem == stem ||
        (audioStem.startsWith(stem) &&
            _separator.hasMatch(audioStem.substring(stem.length)));
  }

  static final _separator = RegExp(r'^[._\s\-\[\(（【]');
}
