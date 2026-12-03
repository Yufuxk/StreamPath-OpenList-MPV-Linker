import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../../data/models/film_catalog_item.dart';
import '../../data/models/film_relation_discovery.dart';
import '../../features/video_cache/video_cache_disk.dart';
import 'film_relation_provider.dart';

typedef _BangumiSubject = ({int? year, Map<String, String> labels});

typedef _BangumiMapping = ({
  FilmDiscoveryLookup lookup,
  Set<FilmDiscoveryScope> parts,
});

extension on _BangumiMapping {
  FilmDiscoveryScope get scope =>
      parts.length == 1 ? parts.single : unknownFilmDiscoveryScope;
}

class BangumiDatasetOffer {
  const BangumiDatasetOffer._({
    required this.archiveName,
    required this.archiveBytes,
    required this.archiveRevision,
    required this.mappingVersion,
    required this.mappingBytes,
    required this.manifest,
    required this.mappingOnly,
    required this.alreadyInstalled,
  });

  final String archiveName, mappingVersion, manifest;
  final int archiveBytes, archiveRevision, mappingBytes;

  final bool mappingOnly, alreadyInstalled;
  int get downloadBytes => (mappingOnly ? 0 : archiveBytes) + mappingBytes;
  int get diskBytes => downloadBytes + _indexBudget;
}

typedef BangumiDatasetVersion = ({int revision, String mapping});
typedef BangumiInstallProgress = ({int received, int total, bool indexing});

/// 本机发现只读取已安装的精简索引。
class BangumiFilmRelationProvider implements FilmRelationProvider {
  BangumiFilmRelationProvider._(this._index)
    : _directory = null,
      _client = null;

  BangumiFilmRelationProvider.managed(Directory directory, {Dio? client})
    : _directory = directory,
      _client =
          client ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              receiveTimeout: const Duration(seconds: 45),
              headers: {
                'User-Agent':
                    'StreamPath (https://github.com/Yufuxk/StreamPath-OpenList-MPV-Linker)',
              },
            ),
          );

  _BangumiIndex? _index;
  final Directory? _directory;
  final Dio? _client;
  ({File file, BangumiDatasetVersion version})? _installed;
  static const _graphBudget = 100;
  static final _indexName = RegExp(
    r'^index-(\d{13})-(\d{16})-([a-f0-9]{40})\.json$',
  );

  @override
  String get id => 'bangumi';

  String get version => installedVersion!.mapping;
  BangumiDatasetVersion? get installedVersion =>
      _installed?.version ??
      (_index == null
          ? null
          : (revision: _index!.revision, mapping: _index!.version));

  Future<void> restoreInstallation() async {
    final folder = _directory;
    if (folder == null || !await folder.exists()) return;
    final entries = await folder.list(followLinks: false).toList();
    // 中断的安装只留下应用创建的临时目录。
    for (final entry in entries.whereType<Directory>()) {
      if (p.basename(entry.path).startsWith('stage-')) {
        await entry.delete(recursive: true);
      }
    }
    final files =
        entries
            .whereType<File>()
            .where((file) => _indexName.hasMatch(p.basename(file.path)))
            .toList()
          ..sort((a, b) => p.basename(b.path).compareTo(p.basename(a.path)));
    if (files.isEmpty) return;
    final file = files.first;
    final name = _indexName.firstMatch(p.basename(file.path))!;
    _installed = (
      file: file,
      version: (revision: int.parse(name[1]!), mapping: name[3]!),
    );
  }

  Future<BangumiDatasetOffer> checkUpdate(CancelToken token) async {
    final latest = await _getJson(
      'https://api.github.com/repos/open-ani/bangumi-tmdb/releases/latest',
      token,
    );
    final tag = latest['tag_name'];
    if (tag is! String || !RegExp(r'^data-[a-f0-9]{40}$').hasMatch(tag)) {
      throw const FormatException('Unsupported Bangumi mapping release');
    }
    final base =
        'https://github.com/open-ani/bangumi-tmdb/releases/download/$tag';
    final manifest = await _getJson(
      '$base/manifest.json',
      token,
      maxBytes: 32 * 1024,
    );
    final archive = manifest['archive'];
    if (manifest['schemaVersion'] != 1 ||
        manifest['sourceCommit'] != tag.substring(5) ||
        archive is! Map ||
        archive['name'] is! String ||
        archive['sha256'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(archive['sha256'] as String)) {
      throw const FormatException('Invalid Bangumi mapping manifest');
    }
    final archiveName = archive['name'] as String;
    final archiveRevision = _archiveRevision(archiveName);
    final archiveRelease = await _getJson(
      'https://api.github.com/repos/bangumi/Archive/releases/tags/archive',
      token,
    );
    final officialArchive = _asset(archiveRelease, archiveName);
    final archiveBytes = officialArchive['size'] as int;
    final mappingBytes = _asset(latest, 'subjects.json')['size'] as int;
    if (archiveBytes > _archiveBudget ||
        mappingBytes > _mappingBudget ||
        officialArchive['digest'] != 'sha256:${archive['sha256']}') {
      throw const FormatException(
        'Bangumi assets exceed budget or disagree with the official archive',
      );
    }
    final installed = installedVersion;
    final version = tag.substring(5);
    final same = installed == (revision: archiveRevision, mapping: version);
    final mappingOnly = same && !((await _localIndex()).hasScopeParts);
    return BangumiDatasetOffer._(
      archiveName: archiveName,
      archiveBytes: archiveBytes,
      archiveRevision: archiveRevision,
      mappingVersion: version,
      mappingBytes: mappingBytes,
      manifest: jsonEncode(manifest),
      mappingOnly: mappingOnly,
      alreadyInstalled:
          (installed != null && installed.revision > archiveRevision) ||
          (same && !mappingOnly),
    );
  }

  static Map _asset(Map release, String name) {
    if (release['assets'] case final List assets) {
      for (final asset in assets.whereType<Map>()) {
        if (asset['name'] == name &&
            asset['size'] is int &&
            (asset['size'] as int) > 0) {
          return asset;
        }
      }
    }
    throw const FormatException('Bangumi release asset is missing');
  }

  Future<bool> install(
    BangumiDatasetOffer offer,
    CancelToken token, {
    required Future<void> Function() checkpoint,
    required void Function(BangumiInstallProgress) onProgress,
    required Future<void> Function() beforePublish,
  }) async {
    final previous = installedVersion;
    final offered = (
      revision: offer.archiveRevision,
      mapping: offer.mappingVersion,
    );
    if (offer.alreadyInstalled ||
        (previous != null && previous.revision > offered.revision) ||
        (offer.mappingOnly
            ? previous != offered || (await _localIndex()).hasScopeParts
            : previous == offered)) {
      return false;
    }
    final folder = _directory!;
    await folder.create(recursive: true);
    if (Platform.isWindows &&
        (videoCacheDisk(folder.path)['available'] as int) < offer.diskBytes) {
      throw const FilmDiscoveryRequestException('bangumiDiskFull');
    }
    final stage = await folder.createTemp('stage-');
    try {
      final archive = File(p.join(stage.path, offer.archiveName));
      final mapping = File(p.join(stage.path, 'subjects.json'));
      final manifest = await File(
        p.join(stage.path, 'manifest.json'),
      ).writeAsString(offer.manifest);
      final total = offer.downloadBytes;
      await _download(
        'https://github.com/open-ani/bangumi-tmdb/releases/download/data-${offer.mappingVersion}/subjects.json',
        mapping,
        offer.mappingBytes,
        token,
        checkpoint,
        (received) =>
            onProgress((received: received, total: total, indexing: false)),
      );
      if (offer.mappingOnly) {
        await checkpoint();
        onProgress((received: total, total: total, indexing: true));
        final previousPath = _installed!.file.path;
        final version = _installed!.version;
        final stagedPath = p.join(stage.path, 'index.json');
        final mappingPath = mapping.path;
        final manifestPath = manifest.path;
        await Isolate.run(() async {
          final previous = await _readPublishedIndex(previousPath, version);
          final meta =
              jsonDecode(await File(manifestPath).readAsString()) as Map;
          final digest =
              (meta['files'] as Map)['subjects.json']['sha256'] as String;
          final mappings = await _readBangumiMappings(
            File(mappingPath),
            digest,
          );
          await _writePublishedIndex((
            revision: previous.revision,
            version: previous.version,
            hasScopeParts: true,
            subjects: previous.subjects,
            claims: previous.claims,
            incoming: previous.incoming,
            bySubject: {
              for (final id in previous.subjects.keys) id: mappings[id]!,
            },
            byWork: previous.byWork,
          ), stagedPath);
        });
        await _publishIndex(stagedPath, version, token, beforePublish);
        return true;
      }
      await _downloadArchive(
        'https://github.com/bangumi/Archive/releases/download/archive/${offer.archiveName}',
        archive,
        offer.archiveBytes,
        token,
        checkpoint,
        (received) => onProgress((
          received: received + offer.mappingBytes,
          total: total,
          indexing: false,
        )),
      );
      await checkpoint();
      onProgress((received: total, total: total, indexing: true));
      await installFiles(
        archive: archive,
        subjects: mapping,
        manifest: manifest,
        stage: stage,
        cancellation: token,
        beforePublish: beforePublish,
      );
      return true;
    } finally {
      await stage.delete(recursive: true);
    }
  }

  Future<void> installFiles({
    required File archive,
    required File subjects,
    required File manifest,
    required Directory stage,
    required CancelToken cancellation,
    required Future<void> Function() beforePublish,
  }) async {
    final stagedPath = p.join(stage.path, 'index.json');
    final filePaths = (archive.path, subjects.path, manifest.path, stagedPath);
    final stamp = await Isolate.run(() => _writeIndex(filePaths));
    await _publishIndex(stagedPath, stamp, cancellation, beforePublish);
  }

  Future<void> _publishIndex(
    String stagedPath,
    BangumiDatasetVersion stamp,
    CancelToken cancellation,
    Future<void> Function() beforePublish,
  ) async {
    if (cancellation.isCancelled) throw cancellation.cancelError!;
    final stampTime = DateTime.now().microsecondsSinceEpoch.toString().padLeft(
      16,
      '0',
    );
    final file = await File(stagedPath).rename(
      p.join(
        _directory!.path,
        'index-${stamp.revision}-$stampTime-${stamp.mapping}.json',
      ),
    );
    try {
      if (cancellation.isCancelled) throw cancellation.cancelError!;
      await beforePublish();
    } on Exception {
      await file.delete();
      rethrow;
    }
    final old = _installed?.file;
    _installed = (file: file, version: stamp);
    _index = null;
    if (old != null && old.path != file.path) {
      try {
        await old.delete();
      } on FileSystemException catch (error) {
        stderr.writeln(
          'Bangumi index cleanup failed: ${error.osError?.errorCode}',
        );
      }
    }
  }

  Future<void> removeInstallation() async {
    final folder = _directory;
    if (folder != null && await folder.exists()) {
      await for (final file in folder.list(followLinks: false)) {
        if (file is File && _indexName.hasMatch(p.basename(file.path))) {
          await file.delete();
        }
      }
    }
    _installed = null;
    if (folder != null) _index = null;
  }

  Future<Map> _getJson(
    String url,
    CancelToken token, {
    int maxBytes = 1024 * 1024,
  }) async {
    final body = (await _request(url, token)).data!;
    final bytes = <int>[];
    await for (final chunk in body.stream) {
      if (bytes.length + chunk.length > maxBytes) {
        throw const FormatException('Bangumi release metadata exceeds budget');
      }
      bytes.addAll(chunk);
    }
    final value = jsonDecode(utf8.decode(bytes));
    if (value is! Map) {
      throw const FormatException('Invalid Bangumi release metadata');
    }
    return value;
  }

  Future<Response<ResponseBody>> _request(
    String url,
    CancelToken token, {
    ({int start, int end})? range,
  }) async {
    var uri = Uri.parse(url);
    for (var redirect = 0; redirect < 6; redirect++) {
      if (uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          !const {
            'api.github.com',
            'github.com',
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
          }.contains(uri.host)) {
        throw const FormatException('Unexpected Bangumi download host');
      }
      final response = await _client!.getUri<ResponseBody>(
        uri,
        cancelToken: token,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (_) => true,
          headers: {
            if (range != null) 'Range': 'bytes=${range.start}-${range.end}',
          },
        ),
      );
      if (response.statusCode == HttpStatus.ok ||
          (range != null && response.statusCode == HttpStatus.partialContent)) {
        return response;
      }
      await response.data?.stream.listen(null).cancel();
      final location = response.headers.value('location');
      if (location == null ||
          !const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
        throw FilmDiscoveryRequestException(
          'bangumiHttp${response.statusCode}',
        );
      }
      uri = uri.resolve(location);
    }
    throw const FormatException('Too many Bangumi download redirects');
  }

  Future<void> _download(
    String url,
    File target,
    int size,
    CancelToken token,
    Future<void> Function() checkpoint,
    void Function(int) update,
  ) async {
    await checkpoint();
    final response = await _request(url, token);
    final output = await target.open(mode: FileMode.write);
    var received = 0;
    try {
      await _writeResponse(response.data!, output, size, checkpoint, (bytes) {
        received += bytes;
        update(received);
      });
    } finally {
      await output.close();
    }
  }

  Future<void> _downloadArchive(
    String url,
    File target,
    int size,
    CancelToken token,
    Future<void> Function() checkpoint,
    void Function(int) update,
  ) async {
    await checkpoint();
    final firstEnd = size <= _archiveChunkSize
        ? size - 1
        : _archiveChunkSize - 1;
    final Response<ResponseBody> first;
    try {
      first = await _request(url, token, range: (start: 0, end: firstEnd));
    } on FilmDiscoveryRequestException catch (error) {
      if (!const {'bangumiHttp416', 'bangumiHttp501'}.contains(error.code)) {
        rethrow;
      }
      await _download(url, target, size, token, checkpoint, update);
      return;
    }
    final output = await target.open(mode: FileMode.write);
    var received = 0;
    void progress(int bytes) {
      received += bytes;
      update(received);
    }

    try {
      if (first.statusCode == HttpStatus.ok) {
        await _writeResponse(first.data!, output, size, checkpoint, progress);
        return;
      }
      await _writeRange(first, output, 0, firstEnd, size, checkpoint, progress);
      for (
        var start = firstEnd + 1;
        start < size;
        start += _archiveChunkSize * _archiveParallelism
      ) {
        final parts = await Future.wait([
          for (
            var offset = 0;
            offset < _archiveParallelism &&
                start + offset * _archiveChunkSize < size;
            offset++
          )
            _downloadArchivePart(
              url,
              target.parent,
              start + offset * _archiveChunkSize,
              size,
              token,
              checkpoint,
              progress,
            ),
        ]);
        for (final part in parts) {
          await for (final data in part.openRead()) {
            await checkpoint();
            await output.writeFrom(data);
          }
          await part.delete();
        }
      }
    } finally {
      await output.close();
    }
  }

  Future<File> _downloadArchivePart(
    String url,
    Directory stage,
    int start,
    int total,
    CancelToken token,
    Future<void> Function() checkpoint,
    void Function(int) progress,
  ) async {
    await checkpoint();
    final end = (start + _archiveChunkSize - 1).clamp(0, total - 1);
    final response = await _request(
      url,
      token,
      range: (start: start, end: end),
    );
    final part = File(p.join(stage.path, 'archive-part-$start'));
    final output = await part.open(mode: FileMode.write);
    try {
      await _writeRange(
        response,
        output,
        start,
        end,
        total,
        checkpoint,
        progress,
      );
    } finally {
      await output.close();
    }
    return part;
  }

  Future<void> _writeRange(
    Response<ResponseBody> response,
    RandomAccessFile output,
    int start,
    int end,
    int total,
    Future<void> Function() checkpoint,
    void Function(int) progress,
  ) async {
    if (response.statusCode != HttpStatus.partialContent ||
        response.headers.value('content-range') != 'bytes $start-$end/$total') {
      await response.data?.stream.listen(null).cancel();
      throw const FormatException('Unexpected Bangumi archive range');
    }
    await _writeResponse(
      response.data!,
      output,
      end - start + 1,
      checkpoint,
      progress,
    );
  }

  Future<void> _writeResponse(
    ResponseBody response,
    RandomAccessFile output,
    int size,
    Future<void> Function() checkpoint,
    void Function(int) progress,
  ) async {
    var received = 0;
    await for (final chunk in response.stream) {
      await checkpoint();
      received += chunk.length;
      if (received > size) {
        throw const FormatException('Bangumi download exceeds expected size');
      }
      await output.writeFrom(chunk);
      progress(chunk.length);
    }
    if (received != size) {
      throw const FormatException('Bangumi download was truncated');
    }
  }

  /// 映射清单绑定归档版本和两个文件的校验值。
  static Future<BangumiFilmRelationProvider> open({
    required File archive,
    required File subjects,
    required File manifest,
    required CancelToken cancellation,
  }) async {
    if (cancellation.isCancelled) throw cancellation.cancelError!;
    final index = await Isolate.run(
      () => _readIndex(archive.path, subjects.path, manifest.path),
    );
    if (cancellation.isCancelled) throw cancellation.cancelError!;
    return BangumiFilmRelationProvider._(index);
  }

  @override
  Future<FilmDiscoveryResult> discover(
    List<FilmDiscoveryLookup> lookups,
    CancelToken cancellation, {
    Set<String> previousOwners = const {},
  }) async {
    if (cancellation.isCancelled) throw cancellation.cancelError!;
    final index = await _localIndex();
    if (cancellation.isCancelled) throw cancellation.cancelError!;
    final roots = {for (final lookup in lookups) ...?index.byWork[lookup]};
    final owners = {
      ...roots,
      for (final id in roots) ...?index.incoming[id],
      for (final id in previousOwners.map(int.tryParse))
        if (index.subjects.containsKey(id)) id!,
    };
    final relevant = {
      ...owners,
      for (final id in owners)
        for (final claim in index.claims[id] ?? const <FilmDiscoveryClaim>[])
          int.parse(claim.target),
    };
    if (relevant.length > _graphBudget) {
      throw const FilmDiscoveryRequestException(
        'tooManyNeighbors',
        isolateItems: true,
      );
    }
    final mappings = {
      for (final lookup in lookups) lookup: <FilmDiscoveryMapping>[],
    };
    final scopes =
        <
          ({FilmDiscoveryLookup lookup, String externalId}),
          FilmDiscoveryScope
        >{};
    for (final id in relevant) {
      final entries = index.bySubject[id] ?? const <_BangumiMapping>[];
      for (final entry in entries) {
        final lookup = entry.lookup;
        final external = '$id';
        scopes[(lookup: lookup, externalId: external)] = entry.scope;
        mappings.putIfAbsent(lookup, () => []).add((
          lookup: lookup,
          externalId: external,
          verified: _verifiedMapping(index, id, entry),
          year: index.subjects[id]!.year,
        ));
      }
    }
    final entities = <FilmDiscoveryEntity>[
      for (final id in relevant)
        (
          id: '$id',
          revision: index.revision,
          seriesLabel: null,
          labels: index.subjects[id]!.labels,
          claims: owners.contains(id)
              ? index.claims[id] ?? const <FilmDiscoveryClaim>[]
              : const <FilmDiscoveryClaim>[],
        ),
    ];
    return FilmDiscoveryResult(
      mappings: mappings,
      scopes: scopes,
      mappingVersion: version,
      reviewOnly: _directory != null,
      entities: entities,
      metadataOnlyEntities: {
        for (final id in relevant.difference(owners)) '$id',
      },
      hits: {
        for (final lookup in lookups)
          if ((index.byWork[lookup] ?? const <int>{}).any(
            (id) =>
                index.claims.containsKey(id) || index.incoming.containsKey(id),
          ))
            lookup,
      },
    );
  }

  @override
  void close() => _client?.close(force: true);

  Future<Set<(String, String, String)>> verifiedScopedMappings() async {
    final index = await _localIndex();
    return {
      for (final entry in index.bySubject.entries)
        if (entry.value.length == 1 &&
            !entry.value.single.scope.wholeWork &&
            _verifiedMapping(index, entry.key, entry.value.single))
          (
            entry.value.single.lookup.identity,
            '${entry.key}',
            entry.value.single.scope.key,
          ),
    };
  }

  Future<_BangumiIndex> _localIndex() async =>
      _index ??= await _loadPublishedIndex();

  Future<_BangumiIndex> _loadPublishedIndex() {
    final ready = _installed;
    if (ready == null) {
      throw const FilmDiscoveryRequestException('bangumiNotInstalled');
    }
    final path = ready.file.path;
    final version = ready.version;
    return Isolate.run(() async {
      try {
        return await _readPublishedIndex(path, version);
      } on TypeError {
        throw const FormatException('Invalid Bangumi index data');
      }
    });
  }
}

typedef _BangumiIndex = ({
  int revision,
  String version,
  bool hasScopeParts,
  Map<int, _BangumiSubject> subjects,
  Map<int, List<FilmDiscoveryClaim>> claims,
  Map<int, Set<int>> incoming,
  Map<int, List<_BangumiMapping>> bySubject,
  Map<FilmDiscoveryLookup, Set<int>> byWork,
});

bool _verifiedMapping(
  _BangumiIndex index,
  int subject,
  _BangumiMapping target,
) {
  if (index.bySubject[subject]!.length != 1) return false;
  final siblings = index.byWork[target.lookup]!;
  if (target.scope.wholeWork) return siblings.length == 1;
  if (target.parts.any((part) => part.season == null) ||
      target.parts
              .map((part) => part.season!)
              .where((season) => season > 0)
              .toSet()
              .length >
          1) {
    return false;
  }
  // 同一季的完整覆盖和相交集区间仍需核实，互不相交的分集映射可以共存。
  return !siblings
      .where((id) => id != subject)
      .any(
        (id) => index.bySubject[id]!
            .where((other) => other.lookup == target.lookup)
            .expand((other) => other.parts)
            .any(
              (other) => target.parts.any(
                (part) =>
                    part.season == other.season &&
                    (part.firstEpisode == null ||
                        other.firstEpisode == null ||
                        (part.firstEpisode! <= other.lastEpisode! &&
                            other.firstEpisode! <= part.lastEpisode!)),
              ),
            ),
      );
}

const _archiveChunkSize = 8 * 1024 * 1024;
const _archiveParallelism = 4;
const _archiveBudget = 768 * 1024 * 1024;
const _mappingBudget = 16 * 1024 * 1024;
const _subjectBudget = 1152 * 1024 * 1024;
const _relationBudget = 96 * 1024 * 1024;
const _indexBudget = 32 * 1024 * 1024;

int _archiveRevision(String name) {
  final date = RegExp(
    r'^dump-(\d{4}-\d{2}-\d{2})\.(\d{2})(\d{2})(\d{2})Z\.zip$',
  ).firstMatch(name);
  if (date == null) throw const FormatException('Invalid Bangumi archive date');
  return DateTime.parse(
    '${date[1]}T${date[2]}:${date[3]}:${date[4]}Z',
  ).millisecondsSinceEpoch;
}

Future<BangumiDatasetVersion> _writeIndex(
  (String, String, String, String) paths,
) async {
  final (archive, mapping, manifest, destination) = paths;
  final index = await _readIndex(archive, mapping, manifest);
  await _writePublishedIndex(index, destination);
  return (revision: index.revision, mapping: index.version);
}

Future<void> _writePublishedIndex(
  _BangumiIndex index,
  String destination,
) async {
  final data = utf8.encode(
    jsonEncode({
      'schema': 1,
      'scopeParts': true,
      'revision': index.revision,
      'version': index.version,
      'subjects': [
        for (final entry in index.subjects.entries)
          [
            entry.key,
            entry.value.year,
            entry.value.labels,
            [
              for (final m in index.bySubject[entry.key]!)
                [
                  m.lookup.type.name,
                  m.lookup.id,
                  m.scope.key,
                  if (m.parts.length > 1)
                    [for (final part in m.parts) part.key],
                ],
            ],
          ],
      ],
      'claims': [
        for (final entry in index.claims.entries)
          for (final entryClaim in entry.value)
            [
              entry.key,
              int.parse(entryClaim.target),
              int.parse(entryClaim.property),
            ],
      ],
    }),
  );
  if (data.length > _indexBudget) {
    throw const FormatException('Bangumi index exceeds budget');
  }
  await File(destination).writeAsBytes(data, flush: true);
}

Future<_BangumiIndex> _readPublishedIndex(
  String path,
  BangumiDatasetVersion expected,
) async {
  final file = File(path);
  if (await file.length() > _indexBudget) {
    throw const FormatException('Bangumi index exceeds budget');
  }
  final data = jsonDecode(await file.readAsString());
  if (data is! Map ||
      data['schema'] != 1 ||
      data['revision'] != expected.revision ||
      data['version'] != expected.mapping) {
    throw const FormatException('Bangumi index version mismatch');
  }
  final subjects = <int, _BangumiSubject>{};
  final bySubject = <int, List<_BangumiMapping>>{};
  final byWork = <FilmDiscoveryLookup, Set<int>>{};
  for (final row in data['subjects'] as List) {
    final subject = row[0] as int;
    subjects[subject] = (
      year: row[1] as int?,
      labels: Map<String, String>.from(row[2] as Map),
    );
    final targets = <_BangumiMapping>[];
    for (final mapping in row[3] as List) {
      final lookup = (
        type: FilmMediaType.values.byName(mapping[0] as String),
        id: mapping[1] as int,
      );
      final keys = mapping.length > 3 ? mapping[3] as List : [mapping[2]];
      targets.add((
        lookup: lookup,
        parts: {
          for (final key in keys) parseFilmDiscoveryScope(key as String)!,
        },
      ));
      byWork.putIfAbsent(lookup, () => {}).add(subject);
    }
    bySubject[subject] = targets;
  }
  final claims = <int, List<FilmDiscoveryClaim>>{};
  final incoming = <int, Set<int>>{};
  for (final row in data['claims'] as List) {
    final owner = row[0] as int;
    final target = row[1] as int;
    final relation = row[2] as int;
    claims
        .putIfAbsent(owner, () => [])
        .add(_bangumiClaim(owner, target, relation, _fact(relation)!));
    incoming.putIfAbsent(target, () => {}).add(owner);
  }
  return (
    revision: expected.revision,
    version: expected.mapping,
    hasScopeParts: data['scopeParts'] == true,
    subjects: subjects,
    claims: claims,
    incoming: incoming,
    bySubject: bySubject,
    byWork: byWork,
  );
}

const _subjectEntry = 'subject.jsonlines';
const _relationEntry = 'subject-relations.jsonlines';
const _maxSubjectRows = 1000000;
const _maxRelationRows = 1500000;

Future<_BangumiIndex> _readIndex(
  String archivePath,
  String mappingPath,
  String manifestPath,
) async {
  final archive = File(archivePath);
  final mappingFile = File(mappingPath);
  final manifestFile = File(manifestPath);
  if (await archive.length() > _archiveBudget ||
      await mappingFile.length() > _mappingBudget ||
      await manifestFile.length() > 32 * 1024) {
    throw const FormatException('Bangumi dataset size limit exceeded');
  }
  final manifest = jsonDecode(await manifestFile.readAsString());
  if (manifest case {
    'schemaVersion': 1,
    'sourceCommit': final String version,
    'archive': {
      'name': final String archiveName,
      'sha256': final String archiveSha,
    },
    'files': {'subjects.json': {'sha256': final String mappingSha}},
  }) {
    final revision = _archiveRevision(archiveName);
    if (!RegExp(r'^[0-9a-f]{40}$').hasMatch(version)) {
      throw const FormatException('Invalid Bangumi dataset version');
    }
    await _checkDigest(archive, archiveSha);
    final bySubject = await _readBangumiMappings(mappingFile, mappingSha);
    final input = InputFileStream(archive.path);
    try {
      final entries = _archiveEntries(input);
      final subjects = <int, _BangumiSubject>{};
      _readArchiveRows(entries[_subjectEntry]!, _maxSubjectRows, (row) {
        if (row case {
          'id': final int id,
          'type': 2,
          'name': final String name,
        } when bySubject.containsKey(id)) {
          if (subjects.containsKey(id)) {
            throw const FormatException('Duplicate archived Bangumi subject');
          }
          final date = row['date'];
          final year = date is String && date.length >= 4
              ? int.tryParse(date.substring(0, 4))
              : null;
          subjects[id] = (
            year: year,
            labels: {
              if (name.isNotEmpty) 'ja': name,
              if (row['name_cn'] case final String cn when cn.isNotEmpty)
                'zh-hans': cn,
            },
          );
        }
      });
      bySubject.removeWhere((id, _) => !subjects.containsKey(id));
      if (bySubject.isEmpty) {
        throw const FormatException('Bangumi archive has no mapped anime');
      }
      final byWork = <FilmDiscoveryLookup, Set<int>>{};
      for (final entry in bySubject.entries) {
        for (final mapping in entry.value) {
          byWork.putIfAbsent(mapping.lookup, () => {}).add(entry.key);
        }
      }
      final claims = <int, List<FilmDiscoveryClaim>>{};
      final incoming = <int, Set<int>>{};
      final statements = <String>{};
      _readArchiveRows(entries[_relationEntry]!, _maxRelationRows, (row) {
        if (row case {
          'subject_id': final int owner,
          'related_subject_id': final int target,
          'relation_type': final int relation,
        }) {
          if (owner == target ||
              !subjects.containsKey(owner) ||
              !subjects.containsKey(target)) {
            return;
          }
          final fact = _fact(relation);
          if (fact == null) return;
          final statement = '$owner:$relation:$target';
          if (!statements.add(statement)) return;
          claims
              .putIfAbsent(owner, () => [])
              .add(_bangumiClaim(owner, target, relation, fact));
          incoming.putIfAbsent(target, () => {}).add(owner);
        } else {
          throw const FormatException('Invalid Bangumi relationship row');
        }
      });
      return (
        revision: revision,
        version: version,
        hasScopeParts: true,
        subjects: subjects,
        claims: claims,
        incoming: incoming,
        bySubject: bySubject,
        byWork: byWork,
      );
    } finally {
      await input.close();
    }
  }
  throw const FormatException('Unsupported Bangumi manifest');
}

Future<Map<int, List<_BangumiMapping>>> _readBangumiMappings(
  File file,
  String digest,
) async {
  await _checkDigest(file, digest);
  final raw = jsonDecode(await file.readAsString());
  if (raw is! Map || raw['schemaVersion'] != 1 || raw['subjects'] is! List) {
    throw const FormatException('Unsupported Bangumi mapping schema');
  }
  final bySubject = <int, List<_BangumiMapping>>{};
  for (final row in raw['subjects'] as List) {
    if (row case {
      'bangumiId': final int id,
      'targets': final List targets,
    } when id > 0 && targets.isNotEmpty) {
      final grouped = <FilmDiscoveryLookup, Set<FilmDiscoveryScope>>{};
      for (final target in targets) {
        final (lookup, scope) = _mapping(target);
        grouped.putIfAbsent(lookup, () => {}).add(scope);
      }
      if (bySubject.containsKey(id)) {
        throw const FormatException('Duplicate Bangumi subject mapping');
      }
      bySubject[id] = [
        for (final entry in grouped.entries)
          (lookup: entry.key, parts: entry.value),
      ];
    } else {
      throw const FormatException('Invalid Bangumi subject mapping');
    }
  }
  if (bySubject.isEmpty || bySubject.length > _maxSubjectRows) {
    throw const FormatException('Invalid Bangumi mapping count');
  }
  return bySubject;
}

(FilmDiscoveryLookup, FilmDiscoveryScope) _mapping(Object? target) {
  if (target case {
    'id': final int id,
    'type': final String type,
  } when id > 0 && (type == 'movie' || type == 'tv')) {
    final data = target as Map;
    if (type == 'movie' &&
        (data.containsKey('season') ||
            data.containsKey('episode') ||
            data.containsKey('episodeEnd'))) {
      throw const FormatException('Scoped Bangumi movie mapping');
    }
    final lookup = (type: FilmMediaType.values.byName(type), id: id);
    if (type == 'movie') return (lookup, wholeFilmDiscoveryWork);
    if (data['season'] case final int season when season >= 0) {
      final first = data['episode'];
      final last = data['episodeEnd'] ?? first;
      if (first == null && last == null) {
        return (
          lookup,
          (
            wholeWork: false,
            season: season,
            firstEpisode: null,
            lastEpisode: null,
          ),
        );
      }
      if (first is int && first > 0 && last is int && last >= first) {
        return (
          lookup,
          (
            wholeWork: false,
            season: season,
            firstEpisode: first,
            lastEpisode: last,
          ),
        );
      }
      throw const FormatException('Invalid Bangumi episode range');
    }
    if (data.containsKey('season') ||
        data.containsKey('episode') ||
        data.containsKey('episodeEnd')) {
      throw const FormatException('Invalid Bangumi season');
    }
    return (lookup, unknownFilmDiscoveryScope);
  }
  throw const FormatException('Invalid Bangumi TMDB target');
}

FilmDiscoveryClaim _bangumiClaim(
  int owner,
  int target,
  int relation,
  FilmDiscoveryFact fact,
) => (
  id: '$owner:$relation:$target',
  fact: fact,
  target: '$target',
  property: '$relation',
  qualified: false,
  rank: 'normal',
  reference: 'https://bgm.tv/subject/$owner',
);

FilmDiscoveryFact? _fact(int relation) => switch (relation) {
  2 => FilmDiscoveryFact.prequel,
  3 => FilmDiscoveryFact.sequel,
  4 => FilmDiscoveryFact.summary,
  5 => FilmDiscoveryFact.original,
  6 || 11 => FilmDiscoveryFact.spinOff,
  10 => FilmDiscoveryFact.alternative,
  12 => FilmDiscoveryFact.mainStory,
  1 || 7 || 8 || 9 || 14 => null,
  _ => FilmDiscoveryFact.unknown,
};

Future<void> _checkDigest(File file, String expected) async {
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(expected) ||
      (await sha256.bind(file.openRead()).first).toString() != expected) {
    throw const FormatException('Bangumi dataset checksum mismatch');
  }
}

Map<String, ArchiveFile> _archiveEntries(InputFileStream input) {
  final archive = ZipDecoder().decodeStream(input);
  final names = <String>{};
  final selected = <String, ArchiveFile>{};
  if (archive.length > 64) {
    throw const FormatException('Too many Bangumi archive entries');
  }
  for (final file in archive) {
    if (!file.isFile ||
        file.isSymbolicLink ||
        !RegExp(r'^[a-z0-9][a-z0-9_.-]*$').hasMatch(file.name) ||
        !names.add(file.name)) {
      throw const FormatException('Unsafe Bangumi archive entry');
    }
    if (file.name != _subjectEntry && file.name != _relationEntry) continue;
    final maxSize = file.name == _subjectEntry
        ? _subjectBudget
        : _relationBudget;
    if (file.size <= 0 || file.size > maxSize) {
      throw const FormatException('Bangumi entry exceeds decoding budget');
    }
    selected[file.name] = file;
  }
  if (!selected.keys.toSet().containsAll({_subjectEntry, _relationEntry})) {
    throw const FormatException('Missing Bangumi archive entries');
  }
  return selected;
}

void _readArchiveRows(
  ArchiveFile file,
  int rowLimit,
  void Function(Map) decode,
) {
  final stream = file.rawContent!.getStream(decompress: false);
  final rows = _BangumiJsonLines(file.size, rowLimit, decode);
  final input = switch (file.compression) {
    CompressionType.deflate => ZLibCodec(
      raw: true,
    ).decoder.startChunkedConversion(rows),
    CompressionType.none => rows,
    _ => throw const FormatException('Unsupported Bangumi archive compression'),
  };
  while (!stream.isEOS) {
    input.add(stream.readBytes(stream.length.clamp(0, 65536)).toUint8List());
  }
  input.close();
}

class _BangumiJsonLines implements Sink<List<int>> {
  _BangumiJsonLines(this.expected, this.rowLimit, this.decode);

  final int expected, rowLimit;
  final void Function(Map) decode;
  final _pending = BytesBuilder();
  int _bytes = 0, _rows = 0;
  static const _lineLimit = 2 * 1024 * 1024;

  @override
  void add(List<int> chunk) {
    _bytes += chunk.length;
    if (_bytes > expected) {
      throw const FormatException('Bangumi decoding limit exceeded');
    }
    final data = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    var start = 0;
    for (var i = 0; i < data.length; i++) {
      if (data[i] != 10) continue;
      final line = Uint8List.sublistView(data, start, i);
      if (_pending.isEmpty) {
        _decodeLine(line);
      } else {
        _append(line);
        _decodeLine(_pending.takeBytes());
      }
      start = i + 1;
    }
    if (start < data.length) _append(Uint8List.sublistView(data, start));
  }

  void _append(Uint8List data) {
    if (_pending.length + data.length > _lineLimit) {
      throw const FormatException('Bangumi row exceeds byte limit');
    }
    _pending.add(data);
  }

  void _decodeLine(Uint8List line) {
    if (++_rows > rowLimit || line.length > _lineLimit) {
      throw const FormatException('Bangumi row limit exceeded');
    }
    final row = jsonDecode(utf8.decode(line));
    if (row is! Map) throw const FormatException('Invalid Bangumi row');
    decode(row);
  }

  @override
  void close() {
    if (_pending.isNotEmpty) _decodeLine(_pending.takeBytes());
    if (_bytes != expected || _rows == 0) {
      throw const FormatException('Truncated or empty Bangumi archive entry');
    }
  }
}
