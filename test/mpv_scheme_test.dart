import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:streampath/data/local/stream_path_config_store.dart';
import 'package:streampath/data/models/mpv_scheme.dart';
import 'package:streampath/data/models/player_config.dart';
import 'package:streampath/data/models/stream_path_config.dart';
import 'package:streampath/features/cache_control/models/cache_intelligence_config.dart';
import 'package:streampath/features/cache_control/models/cache_policy_config.dart';
import 'package:streampath/features/cache_expiration/models/cache_expiration_config.dart';
import 'package:streampath/features/mpv_manager/mpv_launch_preview.dart';
import 'package:streampath/presentation/models/settings_config_draft.dart';

const daily = MpvScheme('daily', '日常', r'D:\MPV\日常');
const cinema = MpvScheme(
  'cinema',
  '电影增强',
  r'D:\MPV\电影  增强 {literal}',
  profile: 'cinema',
);
const anime = MpvScheme(
  'anime',
  'Anime4K',
  r'D:\MPV\动漫 {url}  配置',
  profile: 'anime',
);
const template = [
  '--config-dir=D:/original',
  '--profile=old',
  '--hwdec=auto',
  '--sub-file={subfile}',
  '{url}',
  '--start={start}',
];

void main() {
  MpvSchemeSettings schemes({
    bool automatic = true,
    String? manual = 'daily',
  }) => MpvSchemeSettings(
    schemes: [daily, cinema, anime],
    automatic: automatic,
    manualId: manual,
    categoryIds: {
      MpvMediaCategory.movie: cinema.id,
      MpvMediaCategory.animeSeries: anime.id,
    },
  );

  test('四类互斥，自动、手动和原设置按优先级解析', () {
    final settings = schemes();
    final expected = {
      MpvMediaCategory.movie: cinema,
      MpvMediaCategory.series: daily,
      MpvMediaCategory.animeMovie: daily,
      MpvMediaCategory.animeSeries: anime,
      null: daily,
    };
    for (final entry in expected.entries) {
      final info = entry.key?.mediaInfo;
      expect(settings.select(info).scheme, entry.value);
      expect(schemes(automatic: false).select(info), (
        scheme: daily,
        source: MpvSchemeSource.manual,
      ));
      expect(
        schemes(automatic: false, manual: null).select(info).source,
        MpvSchemeSource.original,
      );
    }
  });

  test('启动预览沿用原分类过滤并将方案路径保持为单项原文', () {
    final source = List.of(template)..insert(2, '--profile=old,list');
    final player = PlayerConfig(
      name: 'mpv',
      executable: 'mpv',
      args: source,
      argInjectionAllEnabled: false,
      argInjectionMovieEnabled: true,
      mpvSchemes: schemes(),
    );
    final movie = previewMpvLaunch(player, MpvMediaCategory.movie.mediaInfo);
    expect(movie.plannedArgs, [
      '--config-dir=${cinema.directory}',
      '--profile=cinema',
      ...template.skip(2),
    ]);
    final series = previewMpvLaunch(
      player,
      MpvMediaCategory.animeSeries.mediaInfo,
    );
    expect(series.plannedArgs, [
      '--config-dir=${anime.directory}',
      '--profile=anime',
      ...template.skip(3),
    ]);
    final dailyPreview = previewMpvLaunch(
      player,
      MpvMediaCategory.animeMovie.mediaInfo,
      settings: schemes(automatic: false),
    );
    expect(dailyPreview.plannedArgs, [
      '--config-dir=${daily.directory}',
      ...template.skip(2),
    ]);
    expect(
      dailyPreview.changes.any(
        (change) => change.action == MpvArgumentAction.omitProfile,
      ),
      true,
    );
    for (final category in [null, ...MpvMediaCategory.values]) {
      expect(
        previewMpvLaunch(
          player,
          category?.mediaInfo,
          settings: schemes(automatic: false, manual: null),
        ).plannedArgs,
        player.argsFor(category?.mediaInfo),
      );
    }
    expect(player.args, source);
    expect(player.argsFor(MpvMediaCategory.movie.mediaInfo), source);
  });

  test('停用配置与复合模板阻止方案生效，保留模板位置与原始调用行为', () {
    final player = PlayerConfig(
      name: 'mpv',
      executable: 'mpv',
      mpvSchemes: schemes(),
      args: [
        '--no-config',
        '--profile={{url}}',
        '--vo=gpu --config-dir=old',
        '--input-conf=D:/old/input.conf',
        '{url}',
      ],
    );
    final preview = previewMpvLaunch(player, null);
    expect(preview.blocked, true);
    expect(preview.plannedArgs, isNull);
    expect(
      preview.conflicts.map((issue) => issue.index),
      unorderedEquals([0, 1, 2, 3]),
    );
    expect(
      previewMpvLaunch(
        player,
        null,
        settings: const MpvSchemeSettings.empty(),
      ).plannedArgs,
      player.args,
    );
    final reset = PlayerConfig(
      name: 'mpv',
      executable: 'mpv',
      mpvSchemes: schemes(),
      args: ['--no-config', '--config=yes', '--', '--profile=media'],
    );
    expect(previewMpvLaunch(reset, null).plannedArgs, [
      '--config-dir=${daily.directory}',
      ...reset.args,
    ]);
  });

  test('旧设置、设置草稿、重启和连接保存保留方案定义及模板', () async {
    final temp = Directory.systemTemp.createTempSync('mpv_scheme_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final path = p.join(temp.path, 'config.json');
    final store = StreamPathConfigStore.forPath(path);
    final draft = SettingsConfigDraft();
    addTearDown(draft.dispose);
    const originalArgs = [...template, '  --volume=17  ', ''];
    const old = StreamPathConfig(playerArgs: originalArgs);
    void load(StreamPathConfig config) => draft.loadFrom(
      fullConfig: config,
      appearance: config.appearance,
      cacheConfig: const CachePolicyConfig(),
      intelligenceConfig: const CacheIntelligenceConfig(),
      expirationConfig: const CacheExpirationConfig(),
    );
    load(StreamPathConfig.fromJson(old.toJson()));
    expect(draft.mpvSchemes.isEmpty, true);
    draft.mpvSchemes = schemes();
    expect(old.mpvSchemes.isEmpty, true);
    load(old);
    expect(draft.mpvSchemes.isEmpty, true);
    final copied = draft.mpvSchemes = schemes().withScheme(
      MpvScheme('copy', '共用配置', anime.directory, profile: 'alternate'),
    );
    expect(draft.buildMpvPreviewPlayer().mpvSchemes, same(copied));
    await store.save(old.copyWithParts(player: draft.buildPlayerConfig()));
    var next = StreamPathConfigStore.forPath(path);
    final saved = await next.load();
    expect(saved.mpvSchemes, copied);
    expect(saved.mpvSchemes.hashCode, copied.hashCode);
    expect(saved.toPlayerConfig().mpvSchemes.toJson(), copied.toJson());
    expect(
      PlayerConfig.fromJson(
        saved.toPlayerConfig().toJson(),
      ).mpvSchemes.toJson(),
      copied.toJson(),
    );
    expect(saved.playerArgs, originalArgs);
    await next.saveConnection(saved.toConnectionConfig());
    next = StreamPathConfigStore.forPath(path);
    expect((await next.load()).mpvSchemes.toJson(), copied.toJson());
    final removed = copied.withoutScheme(anime.id);
    expect(removed.find('copy')!.directory, anime.directory);
    expect(removed.categoryIds[MpvMediaCategory.animeSeries], isNull);
    expect(removed.manualId, daily.id);
  });
}
