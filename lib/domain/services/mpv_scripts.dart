import 'dart:io';

import 'package:path/path.dart' as p;

import '../../data/models/app_language.dart';
import '../../data/models/episode_network_failure_mode.dart';
import '../../data/models/media_entry.dart';
import '../../data/models/subtitle_item.dart';
import 'playback_startup_lua.dart';

/// mpv 注入文件生成器。
///
/// 生成并写入 mpv 播放所需的 Lua 脚本与 m3u 播放列表：
///  - 字幕：外挂字幕优先、播放列表逐集字幕注入；
///  - 字体：为本次播放绑定会话专属字体目录；
///  - 标题：M3U 的 EXTINF 条目名与当前媒体标题脚本；
///  - 状态：当前播放状态上报与命令执行脚本。
///
/// 所有文件写入 [base] 目录，返回文件路径供播放器启动参数引用。
class MpvScripts {
  static Future<String> ensureStartupTrace(
    String output,
    Directory base, {
    required String sessionId,
  }) => _write(
    base,
    _sessionFileName('startup-trace', 'lua', sessionId),
    'local SP_TRACE_OUTPUT = ${_luaQuote(output)}\n$playbackStartupLua',
  );

  /// 普通视频、菜单与 MPLS 共用已解析轨道快照，不产生媒体读取。
  static String mediaInfoSnapshotLua({
    required String outputExpression,
    required String pathExpression,
    String epochExpression = 'nil',
    String programmeExpression = 'nil',
    String programmeTypeExpression = 'nil',
  }) =>
      '''
local function write_media_info()
    local sourcePath = ($pathExpression):gsub("^([%w+.-]+://)[^/]*@", "%1")
    local fields = {"type", "codec", "lang", "title", "external", "albumart", "demux-w", "demux-h", "demux-fps", "demux-bitrate", "demux-samplerate", "demux-channel-count", "dolby-vision-profile", "dolby-vision-level"}
    local tracks = {}
    for _, track in ipairs(mp.get_property_native("track-list", {})) do
        if not track.external and not track.albumart then
            local entry = {}
            for _, field in ipairs(fields) do entry[field] = track[field] end
            table.insert(tracks, entry)
        end
    end
    local record = {epoch = $epochExpression, path = sourcePath, programme = $programmeExpression, programmeType = $programmeTypeExpression, duration = mp.get_property_number("duration", nil), size = mp.get_property_number("file-size", nil), tracks = tracks, video = mp.get_property_native("video-dec-params", {})}
    local ok, text = pcall(utils.format_json, record)
    if not ok or not text then return end
    local temporary = $outputExpression .. ".media.json.tmp"
    local f = io.open(temporary, "w")
    if not f then return end
    f:write(text)
    f:close()
    os.remove($outputExpression .. ".media.json")
    os.rename(temporary, $outputExpression .. ".media.json")
end

''';

  MpvScripts._();

  static const _videoSourceOptions = r'''
local route_utils = require 'mp.utils'
local function video_source()
    local options = mp.get_property_native('options/script-opts') or {}
    return route_utils.parse_json(options['streampath-video-source'] or '{}') or {}
end
''';

  // ── 外挂字体目录注入 ───────────────────────────────────────

  /// 在每个播放项加载前绑定本次会话的字体目录。
  ///
  /// `file-local-options` 保证播放列表切集时继续使用同一目录；旧版 MPV
  /// 不支持 `sub-fonts-dir` 时只跳过设置，不影响媒体和字幕加载。
  static Future<String> ensureFontDirectory(
    String fontDirectory,
    Directory base, {
    required String sessionId,
  }) async {
    final script =
        '''
-- StreamPath: bind the isolated external-font directory for this session.
local FONT_DIR = ${_luaQuote(fontDirectory)}
$_videoSourceOptions
local OPTION = "sub-fonts-dir"
local _, option_error = mp.get_property(OPTION)
if option_error then return end

mp.add_hook("on_load", 5, function()
    mp.set_property("file-local-options/" .. OPTION, video_source().fonts or FONT_DIR)
end)
''';
    return _write(
      base,
      _sessionFileName('streampath-font-directory', 'lua', sessionId),
      script,
    );
  }

  static Future<String> ensurePlaylistFontDirectories(
    List<String?> directories,
    Directory base, {
    required String sessionId,
    ({String path, Set<int> positions, int? initialPosition})? deferredFonts,
    List<String> playlistUrls = const [],
  }) async {
    final values = directories
        .map((path) => path == null ? 'nil' : _luaQuote(path))
        .join(', ');
    final script =
        '''
local FONT_DIRS = {$values}
$_videoSourceOptions
${_deferredFontsLua(deferredFonts)}
local PATHS = {${playlistUrls.map(_luaQuote).join(', ')}}
local OPTION = "sub-fonts-dir"
local _, option_error = mp.get_property(OPTION)
if option_error then return end

mp.add_hook("on_load", 5, function(hook)
    local pos = mp.get_property_number("playlist-pos", -1)
    local route = video_source()
    local cached_fonts = route.fonts
    if cached_fonts then
        mp.set_property("file-local-options/" .. OPTION, cached_fonts)
        return
    end
    if #PATHS > 0 then
        local list = mp.get_property_native("playlist") or {}
        if #list ~= #PATHS then return end
        for i, item in ipairs(list) do if item.filename ~= PATHS[i] then return end end
    end
    local directory = FONT_DIRS[pos + 1]
    ${deferredFonts == null ? '' : 'if not route.cached and defer_fonts(hook, pos, directory) then return end'}
    if directory then
        mp.set_property("file-local-options/" .. OPTION, directory)
    end
end)
''';
    return _write(
      base,
      _sessionFileName('streampath-font-directory', 'lua', sessionId),
      script,
    );
  }

  static String _deferredFontsLua(
    ({String path, Set<int> positions, int? initialPosition})? deferred,
  ) {
    if (deferred == null) return '';
    return '''
local font_utils = require "mp.utils"
local font_mailbox = ${_luaQuote(deferred.path)}
local font_pending = {${deferred.positions.map((pos) => '[$pos] = true').join(', ')}}
local first_font_position = ${deferred.initialPosition ?? 'nil'}
local font_serial = 0
local cancel_pending_fonts
mp.observe_property("playback-abort", "bool", function(_, aborted)
    if aborted and cancel_pending_fonts then cancel_pending_fonts() end
end)
local function defer_fonts(hook, pos, fallback)
    local skip = first_font_position == pos
    first_font_position = nil
    if skip or not font_pending[pos] or mp.get_property("sub-fonts-dir", nil) == nil then return false end
    local request = io.open(font_mailbox .. '.request', 'w')
    if not request then return false end
    font_serial = font_serial + 1
    request:write(tostring(font_serial) .. ':' .. tostring(pos))
    request:close()
    hook:defer()
    local deadline = mp.get_time() + 30
    local acknowledge_by = mp.get_time() + 2
    local acknowledged = false
    local timer
    local function finish(directory)
        cancel_pending_fonts = nil
        timer:kill()
        local path = directory or fallback
        if path then mp.set_property("file-local-options/sub-fonts-dir", path) end
        hook:cont()
    end
    cancel_pending_fonts = function() finish(nil) end
    timer = mp.add_periodic_timer(0.1, function()
        local response = io.open(font_mailbox .. '.response', 'r')
        if response then
            local result = font_utils.parse_json(response:read('*a'))
            response:close()
            if result and result.serial == font_serial then
                if not result.pending then finish(result.path); return end
                acknowledged = true
            end
        end
        local now = mp.get_time()
        if now >= deadline or (not acknowledged and now >= acknowledge_by) then finish(nil) end
    end)
    return true
end
''';
  }

  // ── 单集外挂字幕注入 ───────────────────────────────────────

  /// 写入单集外挂字幕注入脚本。
  ///
  /// [autoSelect] 开启时注入并选中；关闭时仅添加轨道，不改变当前字幕。
  static Future<String> ensureSingleSubtitle(
    SubtitleItem subtitle,
    String Function(String) authUrl,
    Directory base, {
    required bool autoSelect,
    String? sessionId,
  }) async {
    final script =
        '''
-- StreamPath: 单集外挂字幕注入。
local URL = ${_luaQuote(authUrl(subtitle.url))}
local TITLE = ${_luaQuote(subtitle.name)}
local LANG = "${subtitle.language == SubtitleLanguage.chinese ? 'chi' : 'und'}"
local MODE = "${autoSelect ? 'select' : 'auto'}"
mp.register_event("file-loaded", function()
    local previous_sid = mp.get_property("sid", "no")
    mp.commandv("sub-add", URL, MODE, TITLE, LANG)
    if MODE == "auto" then
        mp.add_timeout(0, function()
            mp.set_property("sid", previous_sid)
        end)
    end
end)
''';
    return _write(
      base,
      _sessionFileName('streampath-single-subtitle', 'lua', sessionId),
      script,
    );
  }

  // ── 播放列表逐集字幕 ────────────────────────────────────────

  /// 写入播放列表逐集字幕脚本：每集按 `playlist-pos` 用 `sub-add`
  /// 注入各自字幕；是否自动选中由 [autoSelect] 控制。
  static Future<String> ensurePlaylistSubtitles(
    List<MediaEntry> entries,
    String Function(String) authUrl,
    Directory base, {
    required bool autoSelect,
    String? sessionId,
  }) async {
    final subs = <String>[];
    final titles = <String>[];
    final langs = <String>[];
    for (var i = 0; i < entries.length; i++) {
      final sub = entries[i].subtitle;
      if (sub == null) continue;
      subs.add('SUBS[$i] = ${_luaQuote(authUrl(sub.url))}');
      titles.add('TITLES[$i] = ${_luaQuote(sub.name)}');
      langs.add(
        'LANGS[$i] = "${sub.language == SubtitleLanguage.chinese ? 'chi' : 'und'}"',
      );
    }

    final script =
        '''
-- StreamPath: 播放列表逐集字幕注入。
local SUBS = {}
local TITLES = {}
local LANGS = {}
$_videoSourceOptions
local MODE = "${autoSelect ? 'select' : 'auto'}"
${subs.join('\n')}
${titles.join('\n')}
${langs.join('\n')}
mp.register_event("file-loaded", function()
    local pos = mp.get_property_number("playlist-pos", -1)
    local routed = video_source().subtitle
    local url = routed and routed.url or SUBS[pos]
    if not url then return end
    local previous_sid = mp.get_property("sid", "no")
    mp.commandv("sub-add", url, MODE, routed and routed.name or TITLES[pos],
        routed and routed.lang or LANGS[pos])
    if MODE == "auto" then
        mp.add_timeout(0, function()
            mp.set_property("sid", previous_sid)
        end)
    end
end)
''';
    return _write(
      base,
      _sessionFileName('streampath-playlist-subtitles', 'lua', sessionId),
      script,
    );
  }

  /// 视频开始播放后，仅异步打开当前项的远程音轨。
  static Future<String> ensureExternalAudioTracks(
    List<MediaEntry> entries,
    String Function(String) authUrl,
    Directory base, {
    String? playlistPath,
    bool deferUntilPlaylistChange = false,
    List<int>? initialPlaylistIds,
    int? queueGeneration,
    required AppLanguage language,
    required String sessionId,
  }) {
    final matchEntryId = queueGeneration != null;
    final rows = <String>[];
    for (var i = 0; i < entries.length; i++) {
      final tracks = entries[i].externalAudioTracks
          .map(
            (track) =>
                '{url=${_luaQuote(authUrl(track.url))}, name=${_luaQuote(track.name)}}',
          )
          .join(',');
      rows.add(
        'FILES[$i] = {path=${_luaQuote(authUrl(entries[i].url))}, title=${_luaQuote(_sanitizeTitle(entries[i].title ?? fallbackTitleFromUrl(entries[i].url)))}, tracks={$tracks}}',
      );
    }
    final failure = switch (language) {
      AppLanguage.simplifiedChinese => '外挂音轨加载失败：{name}',
      AppLanguage.traditionalChinese => '外掛音軌載入失敗：{name}',
      AppLanguage.japanese => '外部音声の読み込みに失敗しました：{name}',
      AppLanguage.english => 'External audio failed to load: {name}',
    };
    final script =
        '''
local FILES = {}
$_videoSourceOptions
${rows.join('\n')}
local PLAYLIST = ${_luaQuote(playlistPath ?? '')}
local COUNT = ${entries.length}
local DEFER = $deferUntilPlaylistChange
local FAILURE = ${_luaQuote(failure)}
local generation, started, pending = 0, false, nil
local function playlist_ids(list)
    local ids = {}
    for i, item in ipairs(list) do ids[i] = tostring(item.id) end
    return table.concat(ids, ',')
end
local initial_ids = ${matchEntryId
            ? _luaQuote((initialPlaylistIds ?? []).join(','))
            : initialPlaylistIds == null
            ? "playlist_ids(mp.get_property_native('playlist') or {})"
            : _luaQuote(initialPlaylistIds.join(','))}
local owned_ids = nil
${matchEntryId ? _singleEntryIdentityLua(queueGeneration) : ''}
local function owns_file()
    if $matchEntryId then return owns_single_entry(FILES[0].path, initial_ids) end
    if PLAYLIST ~= '' then
        local actual = mp.get_property('playlist-path', nil)
        if actual then
            if actual:gsub('\\\\', '/'):lower() ~= PLAYLIST:gsub('\\\\', '/'):lower() then return false end
        else
            local list = mp.get_property_native('playlist') or {}
            if #list ~= COUNT then return false end
            local ids = playlist_ids(list)
            if DEFER and ids == initial_ids then return false end
            if owned_ids and owned_ids ~= ids then return false end
            for i, item in ipairs(list) do
                local expected = FILES[i - 1]
                if item.filename ~= expected.path or item.title ~= expected.title then return false end
            end
            owned_ids = ids
        end
    end
    local entry = FILES[${matchEntryId ? '0' : "mp.get_property_number('playlist-pos', -1)"}]
    return entry and entry.path == mp.get_property('path', '')
end
local function reset()
    generation = generation + 1
    started = false
    local old = pending
    pending = nil
    if old then
        old.timer:kill()
        mp.abort_async_command(old.command)
    end
end
local function failed(track)
    mp.msg.warn('External audio load failed')
    mp.osd_message(FAILURE:gsub('{name}', function() return track.name:gsub('%c', ' ') end), 3)
end
mp.register_event('start-file', function()
    reset()
    if DEFER and initial_ids == '' then
        initial_ids = playlist_ids(mp.get_property_native('playlist') or {})
    end
end)
mp.register_event('end-file', reset)
mp.register_event('shutdown', reset)
mp.register_event('playback-restart', function()
    if started or not owns_file() then return end
    started = true
    local epoch = generation
    local entry = FILES[${matchEntryId ? '0' : "mp.get_property_number('playlist-pos', -1)"}]
    local tracks, routed_names = {}, {}
    for _, track in ipairs(video_source().audio or {}) do
        table.insert(tracks, track)
        routed_names[track.name] = true
    end
    for _, track in ipairs(entry.tracks) do
        if not routed_names[track.name] then table.insert(tracks, track) end
    end
    local index = 0
    local function load_next()
        if epoch ~= generation or not owns_file() then return end
        index = index + 1
        local track = tracks[index]
        if not track then return end
        local attempt = {timed_out=false}
        pending = attempt
        attempt.command = mp.command_native_async({'audio-add', track.url, 'auto', track.name}, function(success)
            if epoch ~= generation then return end
            attempt.timer:kill()
            pending = nil
            if not owns_file() then return end
            if not success and not attempt.timed_out then failed(track) end
            load_next()
        end)
        attempt.timer = mp.add_timeout(10, function()
            if epoch ~= generation or pending ~= attempt then return end
            attempt.timed_out = true
            failed(track)
            mp.abort_async_command(attempt.command)
        end)
    end
    load_next()
end)
''';
    return _write(
      base,
      _sessionFileName('streampath-external-audio', 'lua', sessionId),
      script,
    );
  }

  // ── 多集播放列表（m3u） ─────────────────────────────────────

  static String _singleEntryIdentityLua(int generation) =>
      '''
local queue_utils = require 'mp.utils'
local QUEUE_GENERATION = $generation
local owned_entry_id = nil
local function owns_single_entry(expected, initial_ids)
    local list = mp.get_property_native('playlist') or {}
    local item = list[mp.get_property_number('playlist-pos', -1) + 1]
    if not item or item.filename ~= expected then return false end
    if owned_entry_id and owned_entry_id ~= item.id then return false end
    local options = mp.get_property_native('options/script-opts') or {}
    local plan = queue_utils.parse_json(options['streampath-queue'] or '')
    local entry = nil
    for _, candidate in ipairs(plan and plan.entries or {}) do
        if candidate.generation == QUEUE_GENERATION then entry = candidate; break end
    end
    if not entry then return false end
    if entry.entry_id and entry.entry_id ~= item.id then return false end
    if owned_entry_id then return item.id == owned_entry_id end
    for id in (initial_ids or ''):gmatch('[^,]+') do
        if tonumber(id) == item.id then return false end
    end
    owned_entry_id = item.id
    return true
end
''';

  /// 写入 M3U 播放列表，每个条目三行：
  /// ```
  /// #EXTINF:0,<显示标题>
  /// #EXTVLCOPT:force-media-title=<显示标题>
  /// <播放地址>
  /// ```
  /// EXTINF 设置 MPV 播放项标题。播放中的 media-title 由 Lua 或启动参数设置。
  static Future<String> ensurePlaylistM3u(
    List<MediaEntry> entries,
    String Function(String) authUrl,
    Directory base, {
    String? sessionId,
  }) async {
    final lines = <String>['#EXTM3U'];
    for (final e in entries) {
      // 标题来自服务器（文件/目录名），剥离控制字符防止
      // CR/LF 注入额外 m3u 行（#EXTINF/#EXTVLCOPT 是逐行解析的）。
      final title = _sanitizeTitle(e.title ?? fallbackTitleFromUrl(e.url));
      lines.add('#EXTINF:0,$title');
      lines.add('#EXTVLCOPT:force-media-title=$title');
      // URL 行同样剥离控制字符（防止服务器返回的 URL 注入额外行）。
      lines.add(_sanitizeTitle(authUrl(e.url)));
    }
    final file = File(
      p.join(
        base.path,
        _sessionFileName('streampath-playlist', 'm3u', sessionId),
      ),
    );
    await file.parent.create(recursive: true);
    await file.writeAsString('${lines.join('\n')}\n', flush: true);
    return file.path;
  }

  /// 自动切季会重置 playlist-pos；按当前 M3U 身份约束每季资源脚本。
  static Future<String> ensureSeasonResources(
    List<MediaEntry> entries,
    List<String?> fontDirectories,
    String Function(String) authUrl,
    String playlistPath,
    Directory base, {
    required bool subtitleInjectionEnabled,
    required bool autoSelect,
    required String sessionId,
    List<int>? initialPlaylistIds,
    int? queueGeneration,
    ({String path, Set<int> positions, int? initialPosition})? deferredFonts,
  }) async {
    final matchEntryId = queueGeneration != null;
    final paths = <String>[];
    final titles = <String>[];
    final subs = <String>[];
    final subTitles = <String>[];
    final langs = <String>[];
    final fonts = <String>[];
    for (var i = 0; i < entries.length; i++) {
      paths.add('PATHS[$i] = ${_luaQuote(authUrl(entries[i].url))}');
      final title = entries[i].title ?? fallbackTitleFromUrl(entries[i].url);
      titles.add('TITLES[$i] = ${_luaQuote(title)}');
      final subtitle = entries[i].subtitle;
      if (subtitleInjectionEnabled && subtitle != null) {
        subs.add('SUBS[$i] = ${_luaQuote(authUrl(subtitle.url))}');
        subTitles.add('SUB_TITLES[$i] = ${_luaQuote(subtitle.name)}');
        langs.add(
          'LANGS[$i] = "${subtitle.language == SubtitleLanguage.chinese ? 'chi' : 'und'}"',
        );
      }
      if (i < fontDirectories.length && fontDirectories[i] != null) {
        fonts.add('FONT_DIRS[$i] = ${_luaQuote(fontDirectories[i]!)}');
      }
    }
    final script =
        '''
local PLAYLIST = ${_luaQuote(playlistPath)}
local PATHS = {}
${paths.join('\n')}
local COUNT = ${entries.length}
local INITIAL_IDS = ${initialPlaylistIds == null ? 'nil' : _luaQuote(initialPlaylistIds.join(','))}
local owned_ids = nil
local TITLES = {}
local SUBS = {}
local SUB_TITLES = {}
local LANGS = {}
local FONT_DIRS = {}
$_videoSourceOptions
${_deferredFontsLua(deferredFonts)}
local MODE = "${autoSelect ? 'select' : 'auto'}"
${titles.join('\n')}
${subs.join('\n')}
${subTitles.join('\n')}
${langs.join('\n')}
${fonts.join('\n')}
${matchEntryId ? _singleEntryIdentityLua(queueGeneration) : ''}
local function owns_playlist()
    if $matchEntryId then return owns_single_entry(PATHS[0], INITIAL_IDS) end
    local actual = mp.get_property("playlist-path", nil)
    if actual then return actual:gsub("\\\\", "/"):lower() == PLAYLIST:gsub("\\\\", "/"):lower() end
    local list = mp.get_property_native("playlist") or {}
    if #list ~= COUNT then return false end
    local ids = {}
    for i, item in ipairs(list) do
        if item.filename ~= PATHS[i - 1] then return false end
        ids[i] = tostring(item.id)
    end
    local identity = table.concat(ids, ',')
    if INITIAL_IDS and identity == INITIAL_IDS then return false end
    if owned_ids and identity ~= owned_ids then return false end
    owned_ids = identity
    return true
end
mp.add_hook("on_load", 5, function(hook)
    if not owns_playlist() then return end
    local pos = ${matchEntryId ? '0' : 'mp.get_property_number("playlist-pos", -1)'}
    local route = video_source()
    local cached_fonts = route.fonts
    if cached_fonts and mp.get_property("sub-fonts-dir", nil) ~= nil then
        mp.set_property("file-local-options/sub-fonts-dir", cached_fonts)
        return
    end
    local directory = FONT_DIRS[pos]
    ${deferredFonts == null ? '' : 'if not route.cached and defer_fonts(hook, pos, directory) then return end'}
    if directory and mp.get_property("sub-fonts-dir", nil) ~= nil then
        mp.set_property("file-local-options/sub-fonts-dir", directory)
    end
end)
mp.register_event("file-loaded", function()
    if not owns_playlist() then return end
    local pos = ${matchEntryId ? '0' : 'mp.get_property_number("playlist-pos", -1)'}
    local title = TITLES[pos]
    if title then mp.set_property("force-media-title", title) end
    local routed = ${subtitleInjectionEnabled ? 'video_source().subtitle' : 'nil'}
    local subtitle = routed and routed.url or SUBS[pos]
    if not subtitle then return end
    local previous_sid = mp.get_property("sid", "no")
    mp.commandv("sub-add", subtitle, MODE, routed and routed.name or SUB_TITLES[pos],
        routed and routed.lang or LANGS[pos])
    if MODE == "auto" then
        mp.add_timeout(0, function() mp.set_property("sid", previous_sid) end)
    end
end)
''';
    return _write(
      base,
      _sessionFileName('streampath-season-resources', 'lua', sessionId),
      script,
    );
  }

  static String _seasonTransitionLua(String planFile, String markerFile) =>
      '''
local SEASON_PLAN = ${_luaQuote(planFile)}
local SEASON_MARKER = ${_luaQuote(markerFile)}
local function normalized_playlist(value)
    return value:gsub("\\\\", "/"):lower()
end
local function advance_season(last_pos, last_playlist)
    local count = mp.get_property_number("playlist-count", 0)
    if last_pos < 0 or last_pos ~= count - 1 then return end
    local f = io.open(SEASON_PLAN, "r")
    local plan = nil
    if f then
        plan = utils.parse_json(f:read("*a") or "")
        f:close()
    end
    if plan and normalized_playlist(plan.from or "") == normalized_playlist(last_playlist) and
        type(plan.to) == "string" and plan.to ~= "" then
        local ok = mp.commandv("loadlist", plan.to, "replace")
        if ok then
            local marker = io.open(SEASON_MARKER, "w")
            if marker then
                marker:write(plan.to)
                marker:close()
            end
            return
        end
    end
    mp.commandv("quit")
end
''';

  // ── 播放列表标题兜底脚本 ────────────────────────────────────

  /// 每集加载后用播放项标题设置 `force-media-title`，兼容缺少条目标题的版本。
  static Future<String> ensureTitles(
    List<MediaEntry> entries,
    Directory base, {
    String? sessionId,
  }) async {
    final titles = <String>[];
    for (var i = 0; i < entries.length; i++) {
      final title = entries[i].title ?? fallbackTitleFromUrl(entries[i].url);
      titles.add('TITLES[$i] = ${_luaQuote(title)}');
    }

    final script =
        '''
-- StreamPath: 播放列表标题兜底脚本。
local TITLES = {}
${titles.join('\n')}
mp.register_event("file-loaded", function()
    local pos = mp.get_property_number("playlist-pos", -1)
    local title = mp.get_property("playlist/" .. pos .. "/title") or TITLES[pos]
    if title then
        mp.set_property("force-media-title", title)
    end
end)
''';
    return _write(
      base,
      _sessionFileName('streampath-titles', 'lua', sessionId),
      script,
    );
  }

  // ── 当前播放状态上报 ────────────────────────────────────────

  /// 写入当前播放状态上报脚本：
  ///  - `file-loaded` 与 `pause` 变化时，把 `playlist-pos`、当前文件
  ///    URL、暂停状态、当前位置和总时长（二十一行，含缓冲、前向水位
  ///    与蓝光菜单/edition 状态）
  ///    写入 [outFile]；
  ///  - 播放中每秒以及 MPV 退出前刷新状态，供直接关窗时判断完成度；
  ///  - 在 [progressFile] 追加逐媒体 JSONL 结果，明确区分完成、0 秒和
  ///    普通退出位置，避免 watch_later 缺失时旧进度残留；
  ///  - 轮询 [cmdFile] 命令文件，执行暂停/恢复；
  ///  - 播放列表播完进入 idle 时写 `-1` 标记（仅限已加载过文件的场景，
  ///    避免启动瞬间误写）。
  static Future<String> ensureCurrent(
    String outFile,
    String cmdFile,
    Directory base, {
    String? sessionId,
    String? progressFile,
    String? queueFile,
    String? launchEpoch,
    String? reportedPath,
    bool preferPlaylistTitles = false,
    EpisodeNetworkFailureMode? episodeFailureMode,
    String? seasonPlanFile,
    String? seasonMarkerFile,
    bool routeVideoSources = false,
    bool videoSourceResume = false,
  }) async {
    final resolvedProgressFile = progressFile ?? '$outFile.progress.jsonl';
    // 旧版 MPV 可能没有该属性，自动配置也可能在加载文件时覆盖它。
    const playlistTitleOption = '''
local function prefer_playlist_titles()
    local mode = mp.get_property("osd-playlist-entry")
    if mode and mode ~= "title" then
        mp.set_property("osd-playlist-entry", "title")
    end
end
prefer_playlist_titles()
mp.register_event("file-loaded", prefer_playlist_titles)
''';
    final script =
        '''
-- StreamPath: 当前播放状态上报 + 命令执行。
-- OUT 前二十一行保持不变，末两行附已加载的 playlist-path/位置。
--           / buffering(0-100) / net-speed(B/s)
--           / cache-idle(1|0|-1) / 诊断行（speed_src|speed|idle_src|idle_raw）
--           / paused-for-cache / bof-cached / eof-cached / resolution
--           / seeking / playback-restart 序号 / demuxer-cache-duration
--           / fw-bytes / total-bytes / disc-menu-active / current-edition
--           / editions
local utils = require "mp.utils"
local OUT = ${_luaQuote(outFile)}
local CMD = ${_luaQuote(cmdFile)}
local PROGRESS = ${_luaQuote(resolvedProgressFile)}
local EPOCH = ${_luaQuote(launchEpoch ?? '')}
local REPORTED_PATH = ${_luaQuote(reportedPath ?? '')}
${preferPlaylistTitles ? playlistTitleOption : ''}
${seasonPlanFile == null ? 'local advance_season = nil' : _seasonTransitionLua(seasonPlanFile, seasonMarkerFile!)}
local NETWORK_MODE = ${_luaQuote(episodeFailureMode?.name ?? '')}

${mediaInfoSnapshotLua(outputExpression: 'OUT', pathExpression: 'REPORTED_PATH ~= "" and REPORTED_PATH or mp.get_property("path", "")', epochExpression: 'EPOCH', programmeExpression: 'mp.get_property_number("edition", nil)', programmeTypeExpression: '"edition"')}

local wall_clock_base = os.time() * 1000 - mp.get_time() * 1000
mp.register_script_message("streampath-clock", function(value)
    local wall = tonumber(value)
    if wall then wall_clock_base = wall - mp.get_time() * 1000 end
end)
local has_loaded = false
local QUEUE = ${_luaQuote(queueFile ?? '')}
local queue_generation = nil
local catalog_path = nil
local logical_index = nil
local queue_finished = false
local file_loaded_current = false
local file_generation = 0
local playlist_entry_id = nil
local queued_entry, queue_hook = nil, nil
local queue_suspended = false
local function queue_position()
    return logical_index or mp.get_property_number("playlist-pos", -1)
end
local last_playlist_pos = -1
local last_loaded_playlist = ""
local entry_playlist = ""
local entry_end_reason, entry_network_action
local primary_network_url
local other_network_input, primary_open_failed, transport_failed, retryable_transport
local retry_at_end
local http_load_started, http_load_ms, stalled_since, stalled_position, stalled_bytes
local watchdog_failure, reconnect_entry_id, reconnect_position
local end_position, end_duration, end_fps
local last_path = ""
local last_time_pos = -1
local last_duration = -1
local last_entry_recorded = false
local last_entry_completed = false
local entry_started = false
local checkpoint_armed_at = -1
local temporary_checkpoint_active = false
local temporary_clear_written = false
local healthy_since = nil
local was_stalling = false
local restart_serial = 0
${routeVideoSources ? _videoSourceLua(videoSourceResume) : ''}

local function append_progress(outcome, reason, file_error, network_action)
    -- 初次打开即失败时 path 在部分 mpv 版本中可能为空，但 playlist-pos
    -- 仍足以映射原播放项，不能因此丢失恢复事件。
    if last_playlist_pos < 0 and last_path == "" then return end
    local record = {
        epoch = EPOCH,
        outcome = outcome,
        playlist_pos = last_playlist_pos,
        queue_generation = queue_generation,
        file_generation = file_generation,
        playlist_entry_id = playlist_entry_id,
        catalog_path = catalog_path,
        recorded_at = math.floor(wall_clock_base + mp.get_time() * 1000),
        path = last_path,
    }
    ${routeVideoSources ? 'record["progress_target"] = opened_progress_target' : ''}
    if last_time_pos >= 0 then record["position"] = last_time_pos end
    if last_duration > 0 then record["duration"] = last_duration end
    if reason ~= nil and reason ~= "" then record["reason"] = reason end
    if file_error ~= nil and file_error ~= "" then
        record["file_error"] = file_error
    end
    if network_action then
        record["network_action"] = network_action
        record["playlist_path"] = entry_playlist
    end
    if http_load_ms and (outcome == "loaded" or reason == "error") then
        record["load_elapsed_ms"] = http_load_ms
    end
    local ok, line = pcall(utils.format_json, record)
    if not ok or line == nil then return end
    local f = io.open(PROGRESS, "a")
    if f then
        f:write(line .. "\\n")
        f:flush()
        f:close()
    end
end

local function clear_temporary_checkpoint()
    if temporary_clear_written and not temporary_checkpoint_active then return end
    append_progress("temporary_cleared", nil, nil)
    temporary_checkpoint_active = false
    temporary_clear_written = true
    healthy_since = nil
    was_stalling = false
end

local function update_temporary_checkpoint()
    if not has_loaded or mp.get_property_bool("idle-active", false) then return end
    if last_duration > 0 and last_time_pos >= 0 and
        last_time_pos / last_duration >= 0.99 then
        clear_temporary_checkpoint()
        return
    end
    local now = mp.get_time()
    if checkpoint_armed_at < 0 or now < checkpoint_armed_at then return end
    local paused_for_cache = mp.get_property("paused-for-cache", nil)
    local stalling = paused_for_cache == "yes"
    if paused_for_cache == nil then
        local buffering = mp.get_property_number("cache-buffering-state", -1)
        local cache_idle = mp.get_property("demuxer-cache-idle", nil)
        if cache_idle == nil then cache_idle = mp.get_property("cache-idle", nil) end
        stalling = buffering > 0 and buffering < 100 and cache_idle ~= "yes"
    end
    if stalling then
        healthy_since = nil
        if not was_stalling and last_time_pos > 0 then
            append_progress("temporary_checkpoint", nil, nil)
            temporary_checkpoint_active = true
            temporary_clear_written = false
        end
        was_stalling = true
        return
    end
    was_stalling = false
    if mp.get_property_bool("pause", false) then
        healthy_since = nil
        return
    end
    if healthy_since == nil then
        healthy_since = now
    elseif now - healthy_since >= 5 then
        clear_temporary_checkpoint()
    end
end

local function write_status(use_cached_progress, skip_diagnostics)
    if queue_finished then return end
    local pos = queue_position()
    local path = REPORTED_PATH ~= "" and REPORTED_PATH or mp.get_property("path", "")
    local paused = mp.get_property_bool("pause", false)
    local time_pos = mp.get_property_number("time-pos", -1)
    local duration = mp.get_property_number("duration", -1)
    if use_cached_progress then
        if last_time_pos >= 0 then
            time_pos = last_time_pos
        end
        if duration <= 0 and last_duration > 0 then
            duration = last_duration
        end
    else
        if pos >= 0 then
            last_playlist_pos = pos
        end
        if path ~= "" then
            last_path = path
        end
        if time_pos >= 0 then
            last_time_pos = time_pos
        end
        if duration > 0 then
            last_duration = duration
        end
    end
    -- 播放中动态保护采样（第二阶段）：缓冲状态 / 实时下载速度。
    -- 旧版 mpv 或属性不可用时全部回落 -1，监控侧按「未知」降级处理。
    -- shutdown 阶段只保存前五行必要进度，不再同步读取 demuxer-cache-state；
    -- 网络源正在拆卸时该属性可能明显阻塞窗口关闭。
    -- paused-for-cache 是 mpv 因缓存不足暂停播放的真值；
    -- cache-buffering-state 仅作为进度展示，不能结合 idle 推断卡顿。
    -- mpv 0.41 使用 demuxer-cache-idle，旧版本使用 cache-idle。
    -- true 表示 EOF 或缓存当前无需继续读取；优先新名并回退旧名。
    local buffering = -1
    local paused_for_cache = -1
    local idle_raw = "skipped"
    local idle_src = "shutdown-fast"
    local cache_idle = -1
    local net_speed = -1
    local speed_src = "shutdown-fast"
    local bof_cached = -1
    local eof_cached = -1
    local resolution = ""
    local seeking = -1
    local cache_duration = -1
    local forward_cache_bytes = -1
    local total_cache_bytes = -1
    local disc_menu_active = -1
    local disc_menu_raw = mp.get_property("disc-menu-active", nil)
    if disc_menu_raw == "yes" then
        disc_menu_active = 1
    elseif disc_menu_raw == "no" then
        disc_menu_active = 0
    end
    local current_edition = mp.get_property_number("current-edition", -1)
    local editions = mp.get_property_number("editions", -1)
    if not skip_diagnostics then
        buffering = mp.get_property_number("cache-buffering-state", -1)
        local paused_for_cache_raw = mp.get_property("paused-for-cache", nil)
        if paused_for_cache_raw == "yes" then
            paused_for_cache = 1
        elseif paused_for_cache_raw == "no" then
            paused_for_cache = 0
        end
        idle_raw = mp.get_property("demuxer-cache-idle", nil)
        idle_src = "demuxer-cache-idle"
        if idle_raw == nil then
            idle_raw = mp.get_property("cache-idle", nil)
            idle_src = "cache-idle"
        end
        if idle_raw == "yes" then
            cache_idle = 1
        elseif idle_raw == "no" then
            cache_idle = 0
        end
    -- 网络读取速率（bytes/s）：
    -- 1) 首选 `cache-speed` 属性（mpv 0.38+）：与 demuxer-cache-state 的
    --    raw-input-rate 同源同值（demux_reader_state.bytes_per_second，
    --    EMA 平滑）。0.36 起 stream cache 已移除，它就是网络下载速率。
    -- 2) 回退读 demuxer-cache-state 顶层 `raw-input-rate`（0.41 结构
    --    无 reader 子表；该键仅当速率 >0 时存在）。
    -- 3) 旧版 mpv 两者皆无时回落 -1（网络判定降级为缓冲驱动）。
        local cstate = mp.get_property_native("demuxer-cache-state", nil)
        net_speed = mp.get_property_number("cache-speed", nil)
        speed_src = "cache-speed"
        if net_speed == nil then
            speed_src = "cstate"
            if type(cstate) == "table" then
                net_speed = cstate["raw-input-rate"]
                if net_speed == nil then
                    net_speed = cstate["reader"] and cstate["reader"]["bytes_per_second"] or nil
                    if net_speed ~= nil then speed_src = "cstate.reader" end
                end
            end
            if net_speed == nil then net_speed = -1 end
        end
        if type(cstate) == "table" then
            if cstate["bof-cached"] ~= nil then
                bof_cached = cstate["bof-cached"] and 1 or 0
            end
            if cstate["eof-cached"] ~= nil then
                eof_cached = cstate["eof-cached"] and 1 or 0
            end
            forward_cache_bytes = cstate["fw-bytes"] or -1
            total_cache_bytes = cstate["total-bytes"] or -1
        end
        local width = mp.get_property_number("width", -1)
        local height = mp.get_property_number("height", -1)
        if width > 0 and height > 0 then
            resolution = tostring(math.floor(width)) .. "x" .. tostring(math.floor(height))
        end
        seeking = mp.get_property_bool("seeking", false) and 1 or 0
        cache_duration = mp.get_property_number("demuxer-cache-duration", -1)
    end
    local f = io.open(OUT, "w")
    if f then
        -- 第 9 行：诊断行（speed_src|speed|idle_src|idle_raw），供排查
        -- net-speed / cache-idle 缺失。
        f:write(tostring(pos) .. "\\n" .. tostring(path) .. "\\n" ..
            (paused and "1" or "0") .. "\\n" .. tostring(time_pos) .. "\\n" .. tostring(duration) ..
            "\\n" .. tostring(buffering) .. "\\n" .. tostring(net_speed) ..
            "\\n" .. tostring(cache_idle) .. "\\n" .. speed_src .. "|" .. tostring(net_speed) ..
            "|" .. idle_src .. "|" .. tostring(idle_raw) ..
            "\\n" .. tostring(paused_for_cache) .. "\\n" .. tostring(bof_cached) ..
            "\\n" .. tostring(eof_cached) .. "\\n" .. resolution ..
            "\\n" .. tostring(seeking) .. "\\n" .. tostring(restart_serial) ..
            "\\n" .. tostring(cache_duration) ..
            "\\n" .. tostring(forward_cache_bytes) ..
            "\\n" .. tostring(total_cache_bytes) ..
            "\\n" .. tostring(disc_menu_active) ..
            "\\n" .. tostring(current_edition) ..
            "\\n" .. tostring(editions) ..
            "\\n" .. last_loaded_playlist ..
            "\\n" .. tostring(last_playlist_pos) ..
            "\\n" .. tostring(queue_generation or -1) ..
            "\\n" .. (catalog_path or "") ..
            "\\n" .. (file_loaded_current and "1" or "0")
            ${routeVideoSources ? ' .. "\\n" .. opened_video_source .. "\\n" .. (opened_progress_target or "")' : ''})
        f:close()
    end
end

if QUEUE ~= '' then
    local f = assert(io.open(QUEUE, 'r'))
    local initial = f:read('*a')
    f:close()
    -- 追加而非 set，保留 autoload-disabled 等其它 script-opts。
    -- append 不需要 %长度% 前缀，原始 JSON 会完整保存。
    mp.commandv('change-list', 'script-opts', 'append', 'streampath-queue=' .. initial)
end
local function read_queue()
    local options = mp.get_property_native('options/script-opts') or {}
    return utils.parse_json(options['streampath-queue'] or '')
end
local function matches_queue_entry(entry, item)
    if entry.entry_id then return entry.entry_id == item.id end
    if entry.url ~= item.filename then return false end
    for _, id in ipairs(entry.initial_ids or {}) do
        if id == item.id then return false end
    end
    return true
end
${episodeFailureMode == null ? '' : _episodeNetworkFailureLua}
mp.register_event("start-file", function(event)
    ${routeVideoSources ? 'reset_video_source()' : ''}
    file_loaded_current = false
    file_generation = file_generation + 1
    playlist_entry_id = event.playlist_entry_id
    http_load_started, http_load_ms = nil, nil
    stalled_since, stalled_position, stalled_bytes = nil, nil, nil
    watchdog_failure = nil
    retry_at_end, retryable_transport = false, false
    if reconnect_entry_id ~= playlist_entry_id then
        reconnect_entry_id, reconnect_position = nil, nil
    end
    queued_entry = nil
    if QUEUE ~= "" then
        local plan = read_queue()
        logical_index, queue_generation, catalog_path = nil, nil, nil
        if plan and plan.version == 2 then
            local list = mp.get_property_native('playlist') or {}
            for _, item in ipairs(list) do
                if item.id == playlist_entry_id then
                    for _, entry in ipairs(plan.entries) do
                        if matches_queue_entry(entry, item) then queued_entry = entry; break end
                    end
                    break
                end
            end
            if queued_entry then
                logical_index = queued_entry.index
                queue_generation = queued_entry.generation
                catalog_path = queued_entry.catalog_path
            end
        elseif plan then
            logical_index = plan.index
            queue_generation = plan.generation
            catalog_path = plan.catalog_path
        end
    end
    -- 当前曲目不得继承上一集缓存的时长/进度。
    has_loaded = false
    entry_started = true
    entry_playlist = mp.get_property("playlist-path", "")
    entry_end_reason, entry_network_action = nil, nil
    primary_network_url = nil
    other_network_input, primary_open_failed, transport_failed = false, false, false
    end_position, end_duration, end_fps = nil, nil, nil
    last_playlist_pos = -1
    last_path = ""
    last_time_pos = -1
    last_duration = -1
    last_entry_recorded = false
    last_entry_completed = false
    checkpoint_armed_at = -1
    temporary_checkpoint_active = false
    temporary_clear_written = false
    healthy_since = nil
    was_stalling = false
    restart_serial = 0
    local pos = queue_position()
    local path = REPORTED_PATH ~= "" and REPORTED_PATH or mp.get_property("path", "")
    if pos >= 0 then last_playlist_pos = pos end
    if path ~= "" then last_path = path end
end)
local function continue_queue_hook()
    local waiting = queue_hook
    queue_hook = nil
    if waiting then waiting.hook:cont() end
end
mp.add_hook('on_load', 0, function(hook)
    if not queued_entry or not queued_entry.check_before_load then return end
    if queue_suspended then mp.commandv('stop'); return end
    hook:defer()
    queue_hook = {hook=hook, generation=queue_generation, file_generation=file_generation}
    append_progress('loading', nil, nil)
end)
mp.register_script_message('streampath-queue-continue', function(generation, file, start)
    if not queue_hook or queue_hook.generation ~= tonumber(generation) or
        queue_hook.file_generation ~= tonumber(file) then return end
    mp.set_property('file-local-options/start', reconnect_position and tostring(reconnect_position) or start)
    continue_queue_hook()
end)
mp.register_script_message('streampath-queue-abort', function()
    if not queue_hook then return end
    mp.commandv('stop')
    continue_queue_hook()
end)
mp.observe_property('playback-abort', 'bool', function(_, value)
    if value then continue_queue_hook() end
end)
mp.register_script_message('streampath-queue-suspend', function()
    queue_suspended = true
    local keep = playlist_entry_id
    if queue_hook then
        keep = nil
        mp.commandv('stop')
        continue_queue_hook()
    end
    local plan = read_queue()
    if not plan or plan.version ~= 2 then return end
    local list = mp.get_property_native('playlist') or {}
    for i = #list, 1, -1 do
        if list[i].id ~= keep then
            for _, entry in ipairs(plan.entries) do
                if matches_queue_entry(entry, list[i]) then mp.commandv('playlist-remove', i - 1); break end
            end
        end
    end
end)
mp.register_script_message('streampath-queue-resume', function() queue_suspended = false end)
local embedded_window = mp.get_opt('streampath-window-embedded') == 'yes'
local window_drag_options = {}
local function update_window_dragging()
    for _, name in ipairs({'window-dragging', 'input-builtin-dragging'}) do
        if embedded_window then
            local value = mp.get_property_native(name)
            if value ~= nil and window_drag_options[name] == nil then
                window_drag_options[name] = value
                mp.set_property_native(name, false)
            end
        elseif window_drag_options[name] ~= nil then
            mp.set_property_native(name, window_drag_options[name])
            window_drag_options[name] = nil
        end
    end
end
-- 只锁定内嵌窗口的拖动，脱嵌后恢复本次启动读取的用户设置。
update_window_dragging()
mp.register_script_message('streampath-window-mode', function(mode)
    embedded_window = mode == 'embedded'
    update_window_dragging()
end)
mp.register_event("file-loaded", function()
    file_loaded_current = true
    if http_load_started then
        http_load_ms = math.floor((mp.get_time() - http_load_started) * 1000)
        http_load_started = nil
    end
    reconnect_position = nil
    if QUEUE == "" and not embedded_window then mp.set_property_native("fullscreen", true) end
    has_loaded = true
    entry_started = true
    write_media_info()
    last_loaded_playlist = mp.get_property("playlist-path", "")
    -- 起播阶段的瞬时缓冲不建立临时播放点；稳定窗口结束后才启用。
    checkpoint_armed_at = mp.get_time() + 5
    write_status(false, false)
    if QUEUE ~= "" or http_load_ms then append_progress("loaded", nil, nil) end
end)
mp.observe_property("pause", "bool", function()
    write_status(false, false)
end)
mp.observe_property("paused-for-cache", "bool", function()
    if has_loaded then
        write_status(false, false)
        update_temporary_checkpoint()
    end
end)
mp.observe_property("seeking", "bool", function()
    if has_loaded then
        write_status(false, false)
    end
end)
-- 初次起播与 seek 完成后立即采样；尤其要及时保留用户主动跳回 0 秒。
mp.register_event("playback-restart", function()
    if has_loaded and not mp.get_property_bool("idle-active", false) then
        write_media_info()
        restart_serial = restart_serial + 1
        write_status(false, false)
    end
end)
mp.register_event("end-file", function(event)
    if not entry_started or last_entry_recorded then return end
    local reason = event and event["reason"] or "unknown"
    -- Lua 旧版把错误放在 error，新版使用 file_error；同时读取以兼容
    -- mpv 0.34～0.41+。不解析终端文案，不依赖特定 FFmpeg 日志格式。
    local file_error = event and (event["file_error"] or event["error"]) or nil
    -- 提前 EOF 只采信可归属主媒体的传输错误。
    local main_transport_failure = primary_network_url and transport_failed and
        (not other_network_input or (reason == "error" and primary_open_failed))
    if watchdog_failure then
        entry_network_action = NETWORK_MODE
        reason = "error"
        file_error = watchdog_failure
    elseif main_transport_failure then
        local position = end_position or last_time_pos
        local duration = end_duration or last_duration
        local tolerance = math.max(0.25, end_fps and end_fps > 0 and 2 / end_fps or 0)
        local premature_eof = reason == "eof" and position >= 0 and duration > 0 and
            duration - position > tolerance
        if reason == "error" or premature_eof then
            entry_network_action = NETWORK_MODE
            reason = "error"
            last_time_pos = position
            last_duration = duration
            if NETWORK_MODE == "stop" and retryable_transport and
                primary_network_url:match("^https?://") and reconnect_entry_id ~= playlist_entry_id then
                retry_at_end = true
                reconnect_entry_id = playlist_entry_id
                reconnect_position = position >= 0 and math.max(0, position - 2) or nil
                entry_network_action = nil
                reason = "stop"
            end
        end
    end
    entry_end_reason = reason
    last_entry_completed = reason == "eof"
    if not retry_at_end or last_time_pos > 0 then
        append_progress(last_entry_completed and "completed" or "position", reason, file_error, entry_network_action)
    end
    last_entry_recorded = true
end)
if NETWORK_MODE ~= "" or advance_season then
    -- 先处理结束结果，再让 MPV 打开后继条目。
    mp.add_hook("on_after_end_file", 0, function()
        if retry_at_end then
            if mp.commandv("playlist-play-index", "current") then return end
            entry_network_action = "stop"
            append_progress("position", "error", "HTTP media retry rejected", "stop")
        end
        if entry_network_action == "stop" then
            mp.commandv("quit")
            return
        end
        if advance_season and (entry_end_reason == "eof" or entry_network_action == "autoSkip") then
            advance_season(last_playlist_pos, entry_playlist)
        elseif entry_network_action == "autoSkip" and QUEUE == "" and
            last_playlist_pos == mp.get_property_number("playlist-count", 0) - 1 then
            mp.commandv("quit")
        end
    end)
end
mp.register_event("shutdown", function()
    if has_loaded and not last_entry_recorded then
        append_progress("position", "shutdown", nil)
        last_entry_recorded = true
    end
    write_status(true, true)
end)

-- 定期刷新播放进度；idle 时保留专门的 -1 完成标记。
mp.add_periodic_timer(1.0, function()
    if has_loaded and not mp.get_property_bool("idle-active", false) then
        write_status(false, false)
        update_temporary_checkpoint()
    end
end)

-- 命令轮询：执行软件写入的 pause/resume 命令。
mp.add_periodic_timer(0.5, function()
    local f = io.open(CMD, "r")
    if f then
        local cmd = f:read("*a") or ""
        f:close()
        os.remove(CMD)
        if cmd:find("pause") then
            mp.set_property_bool("pause", true)
        elseif cmd:find("resume") then
            mp.set_property_bool("pause", false)
        end
    end
end)

mp.register_script_message("streampath-queue-stop", function()
    if QUEUE ~= "" then mp.commandv("quit") end
end)
mp.register_script_message("streampath-queue-finished", function()
    if QUEUE == "" then return end
    queue_finished = true
    local f = io.open(OUT, "w")
    if f then
        f:write("-1\\n" .. tostring(last_playlist_pos) .. "\\n" .. EPOCH)
        f:close()
    end
    mp.commandv("quit")
end)

-- 末项自然结束后进入 idle 时写 -1 标记。主动停止及播放错误不会写入。
-- 播放中短暂 idle（缓冲/切集间隙）不写：延迟确认仍处于 idle 才写，
-- 避免 UI 误清「继续播放」历史导致下边栏闪烁。
local idle_timer = nil
mp.observe_property("idle-active", "bool", function(name, val)
    if idle_timer then
        idle_timer:kill()
        idle_timer = nil
    end
    if val and has_loaded and QUEUE == "" then
        idle_timer = mp.add_timeout(1.0, function()
            idle_timer = nil
            if last_entry_completed and mp.get_property_bool("idle-active") then
                local f = io.open(OUT, "w")
                if f then
                    f:write("-1\\n" .. tostring(last_playlist_pos) .. "\\n" .. EPOCH)
                    f:close()
                end
            end
        end)
    end
end)
''';
    return _write(
      base,
      _sessionFileName('streampath-current', 'lua', sessionId),
      script,
    );
  }

  static String _videoSourceLua(bool resume) =>
      '''
local video_source_ready = false
local video_request, video_timeout = nil, nil
local opened_video_source = ""
local opened_progress_target = nil
local initial_video = true
local function finish_video_source(route)
    local waiting = video_request
    video_request = nil
    if video_timeout then video_timeout:kill(); video_timeout = nil end
    if route then
        if route.url then
            mp.set_property('stream-open-filename', route.url)
            opened_progress_target = route.progress
            mp.commandv('change-list', 'script-opts', 'append',
                'streampath-video-source=' .. utils.format_json(route))
            if $resume and route.start then
                mp.set_property('file-local-options/start', tostring(route.start))
            end
        end
        opened_video_source = mp.get_property('stream-open-filename', '')
        mp.commandv('script-message', 'streampath-video-opening', opened_video_source)
    end
    if waiting then waiting:cont() end
end
local function reset_video_source()
    finish_video_source(nil)
    if opened_video_source ~= "" then
        mp.commandv('change-list', 'script-opts', 'append', 'streampath-video-source={}')
    end
    opened_video_source = ""
    opened_progress_target = nil
end
mp.register_script_message('streampath-video-ready', function() video_source_ready = true end)
mp.register_script_message('streampath-video-disable', function()
    video_source_ready = false
    finish_video_source({})
end)
mp.register_script_message('streampath-video-response', function(token, payload)
    if video_request and tonumber(token) == file_generation then
        finish_video_source(utils.parse_json(payload) or {})
    end
end)
mp.observe_property('playback-abort', 'bool', function(_, aborted)
    if aborted then finish_video_source(nil) end
end)
mp.add_hook('on_load', -20, function(hook)
    local first = initial_video
    initial_video = false
    local url = mp.get_property('stream-open-filename', '')
    local deferred = url:match('^streampath%-video://') or
        (not url:match('^%a[%w+.-]*://') and not utils.file_info(url))
    if not video_source_ready or first and not deferred then return end
    if QUEUE ~= '' and not queued_entry then return end
    hook:defer()
    video_request = hook
    video_timeout = mp.add_timeout(deferred and 12 or 0.8, function()
        finish_video_source({})
    end)
    mp.commandv('script-message', 'streampath-video-request', tostring(file_generation),
        tostring(queue_generation or -1), mp.get_property('playlist-path', ''),
        tostring(queue_position()), url)
end)
''';

  static const _episodeNetworkFailureLua = r'''
local function network_url(value)
    local scheme = value:match("^([%a][%w+.-]*)://")
    if not scheme then return nil end
    scheme = scheme:lower()
    if scheme == "http" or scheme == "https" or scheme == "ftp" or scheme == "ftps" or
        scheme == "smb" or scheme == "sftp" or scheme == "nfs" or
        scheme == "rtsp" or scheme == "rtmp" then
        return (value:gsub("://[^/@?#]*@", "://"))
    end
end
-- 媒体打开预算从来源确认、起播位置和字体准备结束后开始。
mp.add_hook("on_load", 10, function()
    local url = mp.get_property("stream-open-filename", "")
    if url:match("^streampath%-video://") then
        watchdog_failure = "Video source preparation failed"
        return
    end
    primary_network_url = network_url(url)
    if primary_network_url and primary_network_url:match("^https?://") then
        http_load_started = mp.get_time()
        if reconnect_position then
            mp.set_property("file-local-options/start", tostring(reconnect_position))
        end
    end
    other_network_input = mp.get_property_bool("options/prefetch-playlist", false)
    for _, option in ipairs({"audio-files", "sub-files", "external-files"}) do
        for _, filename in ipairs(mp.get_property_native("options/" .. option) or {}) do
            if network_url(filename) then other_network_input = true end
        end
    end
end)
-- 只约束 HTTP 主媒体；暂停、seek 和仍在供数的缓冲不触发重载。
mp.add_periodic_timer(0.5, function()
    if not entry_started or last_entry_recorded or watchdog_failure or
        not primary_network_url or not primary_network_url:match("^https?://") then return end
    local now = mp.get_time()
    if http_load_started then
        if now - http_load_started < 15 then return end
        http_load_ms = math.floor((now - http_load_started) * 1000)
        watchdog_failure = "HTTP media load timed out"
    elseif file_loaded_current then
        if not mp.get_property_bool("paused-for-cache", false) or
            mp.get_property_bool("pause", false) or mp.get_property_bool("seeking", false) then
            stalled_since, stalled_position, stalled_bytes = nil, nil, nil
            return
        end
        local position = mp.get_property_number("time-pos", nil)
        local cache = mp.get_property_native("demuxer-cache-state", {})
        local bytes = cache["total-bytes"]
        -- 没有新样本时 cache-speed 可能停在最后一次的非零速率。
        local no_input = bytes and bytes == stalled_bytes or
            not bytes and mp.get_property_number("cache-speed", -1) == 0
        if not position or position ~= stalled_position or not no_input then
            stalled_since, stalled_position, stalled_bytes = nil, position, bytes
            return
        end
        stalled_since = stalled_since or now
        if now - stalled_since < 12 then return end
        if reconnect_entry_id ~= playlist_entry_id then
            reconnect_entry_id = playlist_entry_id
            reconnect_position = math.max(0, position - 2)
            stalled_since = now
            if mp.commandv("playlist-play-index", "current") then
                mp.msg.warn("HTTP media stalled; restarting the current entry once")
                return
            end
        end
        watchdog_failure = "HTTP media stalled after retry"
    else
        return
    end
    mp.msg.warn(watchdog_failure)
    local pos = mp.get_property_number("playlist-pos", -1)
    if NETWORK_MODE == "stop" then
        mp.commandv("quit")
    elseif pos + 1 < mp.get_property_number("playlist-count", 0) then
        mp.commandv("playlist-next")
    else
        mp.commandv("playlist-play-index", "none")
    end
end)
mp.add_hook("on_unload", 0, function()
    if not primary_network_url or not file_loaded_current then return end
    local position = mp.get_property_number("time-pos", -1)
    if position > 0 or (position == 0 and last_time_pos <= 0) then end_position = position end
    local duration = mp.get_property_number("duration", -1)
    if duration > 0 then end_duration = duration end
    end_fps = mp.get_property_number("estimated-vf-fps", nil) or
        mp.get_property_number("container-fps", nil)
end)
local transport_errors = {
    "could not connect to server", "couldn't connect to server", "failed to connect",
    "could not resolve host", "couldn't resolve host", "could not resolve proxy",
    "connection refused", "connection reset", "connection timed out", "operation timed out",
    "timeout was reached", "network is unreachable", "no route to host",
    "failure when receiving data from the peer", "failed sending data",
    "server returned nothing", "transferred a partial file", "stream ends prematurely",
    "tls certificate verification failed", "ssl connect error"
}
mp.enable_messages("v")
mp.register_event("log-message", function(event)
    if not primary_network_url then return end
    local prefix = event.prefix or ""
    local message = (event.text or ""):match("^%s*(.-)%s*$")
    if prefix == "stream_callback" or prefix == "stream" or prefix == "curl" or prefix == "lavf" then
        local url = network_url(message:match("^Opening (.+)$") or "")
        if url and url ~= primary_network_url then other_network_input = true end
    end
    if prefix == "stream" then
        local failed_url = network_url(message:match("^Failed to open (.+)%.$") or "")
        if failed_url == primary_network_url then primary_open_failed = true end
    end
    if event.level ~= "warn" and event.level ~= "error" and event.level ~= "fatal" then return end
    message = message:lower()
    if prefix ~= "curl" then
        if not prefix:match("^ffmpeg") then return end
        local protocol, text = message:match("^([%w]+):%s*(.*)")
        if not protocol or not (network_url(protocol .. "://") or protocol == "tcp" or
            protocol == "tls" or protocol == "udp") then return end
        message = text
    end
    local status = tonumber(message:match("^http error (%d%d%d)"))
    if status and (status == 408 or status >= 500 and status < 600) then
        transport_failed = true
        retryable_transport = status == 408 or status == 502 or status == 503 or status == 504
        return
    end
    for _, signal in ipairs(transport_errors) do
        if message:find(signal, 1, true) then
            transport_failed = true
            if signal == "connection refused" or signal == "connection reset" or
                signal:find("timed out", 1, true) or signal == "timeout was reached" then
                retryable_transport = true
            end
            return
        end
    end
end)
''';

  // ── 工具 ───────────────────────────────────────────────────

  /// 从 URL 提取末段文件名作为标题（`pathSegments` 已 percent 解码）。
  static String fallbackTitleFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.pathSegments.isEmpty) return url;
    final last = uri.pathSegments.last;
    return last.isEmpty ? url : last;
  }

  /// Lua 字符串字面量转义。
  static String _luaQuote(String s) =>
      '"${s.replaceAll('\\', '\\\\').replaceAll('"', '\\"').replaceAll('\n', '\\n').replaceAll('\r', '\\r')}"';

  /// 剥离控制字符（标题写入 m3u 的 #EXTINF/#EXTVLCOPT 行，
  /// 逐行解析，控制字符可注入额外行）。
  static String _sanitizeTitle(String title) =>
      title.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ');

  /// 会话安全文件名；未传 [sessionId] 时保持旧文件名兼容。
  static String _sessionFileName(
    String baseName,
    String extension,
    String? sessionId,
  ) {
    if (sessionId == null || sessionId.isEmpty) {
      return '$baseName.$extension';
    }
    return '$baseName-${safeSessionToken(sessionId)}.$extension';
  }

  /// 将会话 ID 转成可安全用于文件名的稳定片段。
  static String safeSessionToken(String sessionId) =>
      sessionId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');

  /// 一个会话生成的全部临时脚本/播放列表文件名。
  static List<String> sessionArtifactNames(String sessionId) {
    final id = safeSessionToken(sessionId);
    return [
      'streampath-single-subtitle-$id.lua',
      'streampath-playlist-subtitles-$id.lua',
      'streampath-font-directory-$id.lua',
      'streampath-playlist-$id.m3u',
      'streampath-titles-$id.lua',
      'streampath-current-$id.lua',
      'streampath-season-transition-$id.lua',
      'streampath-season-resources-${id}_current.lua',
      'streampath-season-resources-${id}_next.lua',
      'streampath-playlist-${id}_next.m3u',
    ];
  }

  /// 写入脚本文件（父目录自动创建）。
  static Future<String> _write(
    Directory base,
    String name,
    String content,
  ) async {
    final file = File(p.join(base.path, name));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
    return file.path;
  }
}
