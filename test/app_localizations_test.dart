import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:streampath/data/models/app_language.dart';
import 'package:streampath/presentation/localization/app_localizations.dart';
import 'package:streampath/presentation/localization/app_text.dart';

void main() {
  test('MCP 权限选项、帮助和冲突提示覆盖四种语言', () {
    const labels = [
      'MCP 自主权限',
      '权限级别',
      '控制 MCP 写入前何时确认，高风险及独占操作始终需要确认。',
      '分级授权',
      '所有写入均确认',
      '高自主执行',
      '低风险写入自动执行，重要批量修改需要确认。',
      '所有写入在执行前均需要确认。',
      '明确要求的低风险写入与重要批量修改可自动执行。',
      '已保存的权限值无效。选择一个选项后保存，以恢复 MCP 写入权限判断。',
      'MCP 权限已更新，请核对当前选项后重新保存。',
    ];
    for (final language in AppLanguage.values) {
      for (final label in labels) {
        expect(
          AppLocalizations(language).text(label),
          language == AppLanguage.simplifiedChinese ? label : isNot(label),
        );
      }
    }
  });

  test('剧集网络失败选项与通知覆盖四种语言', () {
    const labels = [
      '剧集网络播放失败时',
      'MPV 确认网络故障后，关闭播放器或尝试下一集',
      '停止播放',
      '自动切集',
      '网络连接异常，播放已停止',
    ];
    for (final language in AppLanguage.values) {
      final l10n = AppLocalizations(language);
      for (final label in labels) {
        final identical =
            language == AppLanguage.simplifiedChinese ||
            language == AppLanguage.traditionalChinese && label == '停止播放';
        expect(l10n.text(label), identical ? label : isNot(label));
      }
    }
  });
  test('内嵌菜单快捷键设置覆盖四种语言', () {
    const labels = [
      '内嵌播放器菜单快捷键',
      '呼出菜单',
      '向上选择',
      '向下选择',
      '确认选择',
      '关闭菜单',
      '请输入有效的 MPV 快捷键',
      '菜单快捷键不能重复',
      '保存后用于新视频；使用 MPV 按键名称，如 Ctrl+Alt+m。自定义菜单操作键时使用内置菜单。首次编辑前，MPV 中原有的呼出键设置优先。',
    ];
    for (final language in AppLanguage.values) {
      final localizations = AppLocalizations(language);
      for (final label in labels) {
        expect(localizations.text(label), isNotEmpty);
        if (language != AppLanguage.simplifiedChinese) {
          expect(localizations.text(label), isNot(label));
        }
      }
    }
  });
  test('自定义播放列表的操作与动态数量覆盖四种语言', () {
    for (final language in AppLanguage.values) {
      final l10n = AppLocalizations(language);
      for (final text in [
        '播放列表',
        '以本作品创建播放列表',
        '以本季创建播放列表',
        '以本集创建播放列表',
        '以本资源创建播放列表',
        '加入播放列表…',
        '自动追加范围：本作品',
        '固定所选版本，不自动追加',
        '只读镜像',
        '复制为自定义播放列表',
        '播放列表条目不可用，请检查来源或资源',
        '自定义播放列表需要 MPV 播放器',
        '拖动排序',
      ]) {
        expect(
          l10n.text(text),
          language == AppLanguage.simplifiedChinese ? text : isNot(text),
          reason: '${language.name}: $text',
        );
      }
      expect(l10n.format('成员数量：{count}', {'count': 7}), contains('7'));
      expect(l10n.format('未映射资源未纳入：{count}', {'count': 2}), contains('2'));
    }
  });
  test('外挂音轨设置和加载失败提示覆盖四种语言', () {
    for (final language in AppLanguage.values) {
      final l10n = AppLocalizations(language);
      for (final source in [
        '自动加载外挂音轨',
        '播放开始后加载同目录同名前缀的音轨，保留当前音轨选择，仅支持 MPV',
        '外挂音轨加载失败：{name}',
      ]) {
        if (language != AppLanguage.simplifiedChinese) {
          expect(l10n.text(source), isNot(source));
        }
      }
      expect(
        l10n.format('外挂音轨加载失败：{name}', {'name': 'movie.flac'}),
        contains('movie.flac'),
      );
    }
  });
  test('启动参数分类注入文案覆盖四种语言', () {
    // 繁中与简中同形的条目只校验能取到文案。
    const identicalInTraditional = {'全部注入', '动漫注入', '电影注入', '剧集注入'};
    for (final language in AppLanguage.values) {
      final l10n = AppLocalizations(language);
      for (final source in [
        '全部注入',
        '每次播放都注入启动参数；关闭后改为按分类注入',
        '动漫注入',
        '影片元数据包含动画类型时注入',
        '电影注入',
        '影片元数据为电影时注入',
        '剧集注入',
        '影片元数据为剧集时注入',
        '关闭「全部注入」后，仅在影片元数据命中已开启的分类时注入附加参数。',
        '含 {url}、{subfile}、{start} 的行始终注入；没有影视库元数据的播放不注入附加参数。',
      ]) {
        final translated = l10n.text(source);
        expect(
          translated.trim(),
          isNotEmpty,
          reason: '${language.name}: $source',
        );
        if (language == AppLanguage.simplifiedChinese ||
            (language == AppLanguage.traditionalChinese &&
                identicalInTraditional.contains(source))) {
          continue;
        }
        expect(translated, isNot(source), reason: '${language.name}: $source');
      }
    }
  });

  test('侧边栏、平铺和索引文案覆盖四种语言', () {
    const sources = [
      '网络文件夹',
      '文件夹',
      '来源不可用，请在文件夹中重新挂载',
      '启用影视库',
      '刮削、背景与媒体探测',
      '添加服务器以浏览文件夹',
      '添加本地文件夹以开始浏览',
      '切换侧边栏显示模式',
      '简略模式',
      '展开侧边栏',
      '上次浏览目录',
      '临时缓存',
      '持久缓存',
      '平铺浏览',
      '列表浏览',
      '搜索全部挂载',
      '搜索文件和文件夹',
      '刷新客户端索引',
      '各来源索引状态',
      '全部已挂载来源',
      '返回根目录',
    ];
    for (final language in AppLanguage.values) {
      final l10n = AppLocalizations(language);
      for (final source in sources) {
        expect(
          l10n.text(source),
          language == AppLanguage.simplifiedChinese ? source : isNot(source),
          reason: '${language.name}: $source',
        );
      }
      expect(l10n.format('已索引 {count} 项', {'count': 3}), contains('3'));
    }
  });

  test('四种语言使用稳定 Locale 与原生选项名称', () {
    expect(AppLanguage.simplifiedChinese.locale.toLanguageTag(), 'zh-Hans-CN');
    expect(AppLanguage.traditionalChinese.locale.toLanguageTag(), 'zh-Hant-TW');
    expect(AppLanguage.japanese.locale.toLanguageTag(), 'ja-JP');
    expect(AppLanguage.english.locale.toLanguageTag(), 'en-US');
    expect(AppLanguage.values.map((language) => language.nativeLabel), [
      '简体中文',
      '繁體中文',
      '日本語',
      'English',
    ]);
  });

  testWidgets('项目文案与 Flutter 内置控件同时切换为英文', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        locale: Locale('en', 'US'),
        supportedLocales: [Locale('zh', 'CN'), Locale('en', 'US')],
        localizationsDelegates: [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: Scaffold(body: AppText('基础设置')),
      ),
    );

    expect(find.text('Basic settings'), findsOneWidget);
    final context = tester.element(find.byType(Scaffold));
    expect(MaterialLocalizations.of(context).okButtonLabel, 'OK');
  });

  test('动态状态前缀可在保留文件名时翻译', () {
    const english = AppLocalizations(AppLanguage.english);
    expect(english.text('正在播放：movie.mkv'), 'Playing: movie.mkv');
  });

  test('特典列表与字体串用设置覆盖四种语言', () {
    const labels = [
      '特典播放列表',
      '关闭特典递归',
      '仅 OVA 与番外',
      '全部特典视频',
      '扫描视频文件夹内的特典目录',
      '扫描与视频文件夹同级的特典目录',
      '特典字体串用',
      '当前视频没有同目录字体时，使用播放列表根目录的字体',
      '部分特典目录未能读取，播放列表可能不完整',
      '未找到上次播放的视频，请检查文件或特典设置',
    ];
    for (final language in AppLanguage.values) {
      final localization = AppLocalizations(language);
      for (final label in labels) {
        expect(localization.text(label), isNotEmpty);
        if (language != AppLanguage.simplifiedChinese) {
          expect(localization.text(label), isNot(label));
        }
      }
    }
  });

  test('音频歌词设置覆盖四种语言', () {
    const labels = [
      '音频歌词',
      '设置 MPV 窗口内歌词的动态显示和样式。',
      '歌词字体',
      '填写 MPV 可用的字体名称；留空使用 Arial。',
      '歌词描边粗细',
      '歌词整体透明度',
    ];
    for (final language in AppLanguage.values) {
      final localization = AppLocalizations(language);
      for (final label in labels) {
        expect(localization.text(label), isNotEmpty);
        if (language != AppLanguage.simplifiedChinese) {
          expect(localization.text(label), isNot(label));
        }
      }
    }
  });

  test('OpenList 动态能力摘要按模板翻译且保留版本与状态', () {
    const template =
        '后台 {version} 能力：基础 WebDAV {webDav}；索引搜索 {indexSearch}；索引更新 {indexUpdate}；存储恢复 {storageRecovery}。尚不可证明的功能会按端点响应失败关闭。';
    const english = AppLocalizations(AppLanguage.english);

    expect(
      english.format(template, {
        'version': 'v4.1.4',
        'webDav': english.text('可用'),
        'indexSearch': english.text('可用'),
        'indexUpdate': english.text('不可用'),
        'storageRecovery': english.text('尚不可证明'),
      }),
      'Backend v4.1.4 capabilities: Basic WebDAV available; index search '
      'available; index update unavailable; storage recovery unconfirmed. '
      'Features that cannot be confirmed are disabled when their endpoints '
      'fail to respond.',
    );
  });

  test('动态设置状态与数值模板可切换四种语言', () {
    const english = AppLocalizations(AppLanguage.english);
    const japanese = AppLocalizations(AppLanguage.japanese);
    const traditional = AppLocalizations(AppLanguage.traditionalChinese);

    expect(
      english.format('状态：{status}', {'status': english.text('正在更新')}),
      'Status: Updating',
    );
    expect(japanese.format('已处理条目：{count}', {'count': 42}), '処理済み項目：42');
    expect(
      traditional.format('上次更新时间：{time}', {'time': '2026-08-24'}),
      '上次更新時間：2026-08-24',
    );
  });

  test('英文动态界面文案不残留简体中文固定文本', () {
    const english = AppLocalizations(AppLanguage.english);
    final samples = <String>[
      english.text('保存收藏失败：disk error'),
      english.text('音频已暂停：song.flac'),
      english.text('继续播放 ISO：DISC.iso'),
      english.text('当前最多同时保留 4 个音频会话，请先关闭或删除一个音频下边栏后再播放。'),
      english.text('数据库维护完成，已创建 2 个备份'),
      english.format('排序：{mode} · {direction}', {
        'mode': english.text('名称'),
        'direction': english.text('升序'),
      }),
      english.format('Windows {major}.{minor}（内部版本 {build}）', {
        'major': 10,
        'minor': 0,
        'build': 26100,
      }),
      english.format('未在当前服务器目录中找到「{name}」', {'name': 'movie.mkv'}),
    ];

    expect(samples, everyElement(isNot(contains(RegExp(r'[一-龥]')))));
  });

  test('ISO 流式播放进度、取消与错误文案覆盖四种语言', () {
    const expectedTitles = <AppLanguage, String>{
      AppLanguage.simplifiedChinese: 'ISO 远程播放系统',
      AppLanguage.traditionalChinese: 'ISO 遠端播放系統',
      AppLanguage.japanese: 'ISO リモート再生システム',
      AppLanguage.english: 'ISO remote playback system',
    };
    const expectedCancelling = <AppLanguage, String>{
      AppLanguage.simplifiedChinese: '正在取消…',
      AppLanguage.traditionalChinese: '正在取消…',
      AppLanguage.japanese: 'キャンセルしています…',
      AppLanguage.english: 'Cancelling…',
    };

    for (final language in AppLanguage.values) {
      final localizations = AppLocalizations(language);
      expect(localizations.text('ISO 远程播放系统'), expectedTitles[language]);
      expect(localizations.text('正在取消…'), expectedCancelling[language]);
      expect(localizations.text('正在启动 ISO Bridge…'), isNotEmpty);
      expect(localizations.text('正在探测 ISO 流式读取…'), isNotEmpty);
      expect(localizations.text('已取消 ISO 播放'), isNotEmpty);
      expect(localizations.text('ISO 流式播放失败：{message}'), isNotEmpty);
      expect(localizations.text('ISO 播放流提前结束'), isNotEmpty);
      expect(
        localizations.format(
          '{path}  ·  第 {episode}/{total} 集  ·  已播放 {duration}',
          {'path': 'BD', 'episode': 2, 'total': 4, 'duration': '02:03'},
        ),
        contains('2'),
      );
      expect(localizations.text('还没有收藏 ISO'), isNotEmpty);
      final rangeError = localizations.text('当前 WebDAV 源不支持 ISO 流式随机读取');
      if (language != AppLanguage.simplifiedChinese) {
        expect(rangeError, isNot('当前 WebDAV 源不支持 ISO 流式随机读取'));
      }
    }
  });

  test('WebDAV 视频准备与字体缓存文案覆盖四种语言', () {
    const labels = [
      '普通视频播放准备',
      '正在读取视频目录…',
      '正在生成播放列表…',
      '正在匹配外挂字幕…',
      '正在查找外挂字体…',
      '正在准备播放列表…',
      '正在下载外挂字体…',
      '已使用缓存字体',
      '正在启动播放器…',
      '缓存 WebDAV 外挂字体',
      '保留续播媒体所需字体，重播时直接使用已下载文件',
    ];
    for (final language in AppLanguage.values) {
      final l10n = AppLocalizations(language);
      for (final label in labels) {
        expect(l10n.text(label), isNotEmpty);
        if (language != AppLanguage.simplifiedChinese) {
          expect(l10n.text(label), isNot(label));
        }
      }
    }
  });

  test('本地存储与蓝光菜单新增文案覆盖四种语言', () {
    const sources = <String>[
      '网络存储',
      '本地存储',
      '添加本地文件夹',
      '选择本地文件夹',
      '本地蓝光菜单需要使用 MPV 播放器',
      '请选择本地 Blu-ray 的播放方式。菜单失败时不会自动切换模式。',
      '蓝光菜单播放',
      '主标题模式',
      '本地蓝光路径不存在或不可访问',
    ];

    for (final language in AppLanguage.values) {
      final localizations = AppLocalizations(language);
      for (final source in sources) {
        final translated = localizations.text(source);
        expect(translated, isNotEmpty);
        if (language != AppLanguage.simplifiedChinese) {
          expect(translated, isNot(source));
        }
      }
    }
    expect(
      const AppLocalizations(
        AppLanguage.english,
      ).format('已挂载 {count} 个本地文件夹', {'count': 2}),
      '2 local folders mounted',
    );
  });

  test('本地蓝光续播、诊断与索引运行时文案覆盖四种语言', () {
    const exactSources = <String>[
      '本地蓝光内容已变更，已忽略旧续播位置',
      '可继续上次播放的 Title，也可以从头打开菜单或主标题。',
      '从头打开菜单',
      '继续上次标题',
      '无法确认对应蓝光播放器进程，未删除播放会话',
      '本地蓝光播放服务已关闭',
      '本地蓝光内容已变更，请从头播放',
      '未配置播放器路径，请先在「设置」中配置',
      '公开设置接口可访问',
      '公开设置接口未返回 OpenList/AList JSON envelope',
      '视频 SQLite',
      '音频 SQLite',
      '音频进度数据库未初始化',
      '目录缓存',
      'Hive 已打开',
      'Hive 尚未初始化',
      '当前未连接，未执行网络检查',
      '根目录认证请求成功',
      '播放器路径',
      '播放器文件不存在',
      '播放器文件存在',
      '播放器可从 PATH 解析',
      'PATH 中未找到播放器',
      '无法完成 PATH 解析检查',
      '没有活动 MPV 会话',
      '只读属性查询成功',
      '活动会话的 IPC 查询失败',
      '自动恢复未启用',
      '后台地址无效',
      '数据目录写入',
      '创建、刷新与删除测试文件成功',
      'PRAGMA quick_check 通过',
      '完整性检查报告异常',
      '配置与迁移',
      '配置版本、迁移记录或凭据存在异常',
      '配置版本有效，迁移与凭据状态正常',
      '请先配置有效的 OpenList/AList 后台地址',
      '普通用户 Token 无效，请填写具有搜索权限的最小权限 Token',
      'OpenList/AList 返回了无法识别的索引状态',
      '索引能力探测异常，请检查后台地址和网络连接',
      '索引更新请求正在处理，请勿重复提交',
      'OpenList/AList 正在更新索引，本次请求已跳过',
      '索引更新已提交，OpenList/AList 将在后台执行',
      '索引更新请求异常，请检查后台地址和网络连接',
      '无法解析服务端最大索引深度；已禁止提交索引更新',
      '未配置普通用户账号密码',
      '未配置管理员账号密码',
      '登录成功',
      '普通用户账号启用了 2FA，请填写独立的普通用户 Token',
      '管理员账号启用了 2FA，请填写独立的管理员 Token',
      '普通用户登录请求超过总时间限制',
      '管理员登录请求超过总时间限制',
    ];
    const dynamicSources = <String>[
      '读取本地蓝光续播记录失败：disk error',
      '本地蓝光已暂停：DISC.iso',
      '正在播放本地蓝光：DISC.iso',
      '继续播放本地蓝光：DISC.iso',
      '重新连接失败：network error',
      '无法启动播放器「mpv.exe」：文件不存在或路径错误',
      '播放器启动失败：process error',
      '播放器文件不存在：mpv.exe',
      '公开设置接口返回 code 500：backend error',
      '公开设置接口返回 HTTP 500',
      '认证或网络请求失败：network error',
      '公开设置接口请求失败：network error',
      '写入检查失败：access denied',
      '索引搜索失败：backend error',
      '索引状态不可用：当前后台缺少 /api/admin/index/progress 端点',
      '读取索引状态失败：backend error',
      '无法读取索引状态：backend error',
      '索引增量更新不可用：当前后台缺少 /api/admin/index/update 端点；不会回退为全量构建',
      '索引更新未启动：backend error',
      '无法读取当前用户根路径：backend error',
      '无法读取最大索引深度：backend error；已禁止提交索引更新',
      '读取 OpenList/AList 能力失败：backend error',
      '普通用户登录请求异常：backend error',
      '管理员登录请求异常：backend error',
      '普通用户登录失败：bad credentials',
      '管理员登录失败：bad credentials',
    ];

    for (final language in const [AppLanguage.japanese, AppLanguage.english]) {
      final localizations = AppLocalizations(language);
      for (final source in [...exactSources, ...dynamicSources]) {
        expect(
          localizations.text(source),
          isNot(source),
          reason: '${language.name}: $source',
        );
      }
    }

    const english = AppLocalizations(AppLanguage.english);
    for (final source in [...exactSources, ...dynamicSources]) {
      expect(
        english.text(source),
        isNot(contains(RegExp(r'[一-龥]'))),
        reason: source,
      );
    }
  });
}
