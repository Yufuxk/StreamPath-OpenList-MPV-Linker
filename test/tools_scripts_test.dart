import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempDir;
  late Directory projectDir;
  late Directory toolsDir;
  late Map<String, String> isolatedEnvironment;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('streampath_tools_');
    projectDir = Directory(p.join(tempDir.path, 'project'))..createSync();
    toolsDir = Directory(p.join(projectDir.path, 'tools'))..createSync();
    File(
      p.join(projectDir.path, 'pubspec.yaml'),
    ).writeAsStringSync('name: streampath_tool_fixture\n');

    final sourceTools = Directory(p.join(Directory.current.path, 'tools'));
    for (final name in const <String>[
      'build.ps1',
      'release_common.ps1',
      'package.ps1',
      'package_cli.ps1',
      'cleanup.ps1',
      'run.ps1',
      'benchmark_iso_phase1.ps1',
      'benchmark_iso_phase4.ps1',
    ]) {
      File(
        p.join(sourceTools.path, name),
      ).copySync(p.join(toolsDir.path, name));
    }

    final fakeUser = Directory(p.join(tempDir.path, 'user'))..createSync();
    final fakeAppData = Directory(p.join(fakeUser.path, 'AppData', 'Roaming'))
      ..createSync(recursive: true);
    final fakeLocalAppData = Directory(
      p.join(fakeUser.path, 'AppData', 'Local'),
    )..createSync(recursive: true);
    final fakeTemp = Directory(p.join(tempDir.path, 'temp'))..createSync();
    isolatedEnvironment = <String, String>{
      ...Platform.environment,
      'USERPROFILE': fakeUser.path,
      'APPDATA': fakeAppData.path,
      'LOCALAPPDATA': fakeLocalAppData.path,
      'TEMP': fakeTemp.path,
      'TMP': fakeTemp.path,
    }..removeWhere((key, _) => key.toLowerCase() == 'psmodulepath');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  File fixtureFile(String relativePath, [String contents = 'sentinel']) {
    final file = File(p.join(tempDir.path, relativePath));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(contents);
    return file;
  }

  Future<({int exitCode, String output})> runScript(
    String name, {
    List<String> arguments = const <String>[],
    List<String> inputLines = const <String>[],
    Map<String, String>? environment,
  }) async {
    final process = await Process.start(
      'powershell.exe',
      <String>[
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        p.join(toolsDir.path, name),
        ...arguments,
      ],
      workingDirectory: tempDir.path,
      environment: environment ?? isolatedEnvironment,
      includeParentEnvironment: false,
    );
    final stdoutFuture = process.stdout
        .transform(systemEncoding.decoder)
        .join();
    final stderrFuture = process.stderr
        .transform(systemEncoding.decoder)
        .join();
    for (final line in inputLines) {
      process.stdin.writeln(line);
    }
    await process.stdin.close();
    final exitCode = await process.exitCode;
    final output = '${await stdoutFuture}${await stderrFuture}';
    return (exitCode: exitCode, output: output);
  }

  Future<void> createJunction(String link, String target) async {
    final result = await Process.run('powershell.exe', <String>[
      '-NoProfile',
      '-Command',
      r'& { param($link, $target) New-Item -ItemType Junction -Path $link -Target $target -ErrorAction Stop | Out-Null }',
      link,
      target,
    ], environment: isolatedEnvironment);
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
  }

  test('build 以真实项目根为边界并拒绝项目内部打包目标', () async {
    final target = Directory(p.join(projectDir.path, 'inside-package'));

    final result = await runScript(
      'build.ps1',
      arguments: <String>['-ValidateTargetOnly', '-Target', target.path],
    );

    expect(result.exitCode, isNot(0), reason: result.output);
    expect(target.existsSync(), isFalse);
  });

  test('发布工具修正继承和显式 Low 标签且保留文件内容与 DACL', () async {
    fixtureFile(p.join('project', 'tools', 'integrity_fixture.ps1'), r'''
$ErrorActionPreference = 'Stop'
# 显式加载 Windows PowerShell 自带模块，隔离测试宿主的模块路径。
$env:PSModulePath = Join-Path $PSHOME 'Modules'
Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -ErrorAction Stop
. (Join-Path $PSScriptRoot 'release_common.ps1')
$Output = Join-Path (Split-Path $PSScriptRoot -Parent) 'release-fixture'
New-Item -ItemType Directory -Path $Output | Out-Null
& "$env:SystemRoot\System32\icacls.exe" $Output /setintegritylevel '(OI)(CI)L' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not create low integrity fixture.' }
$Exe = Join-Path $Output 'probe.exe'
Copy-Item -LiteralPath "$env:SystemRoot\System32\whoami.exe" -Destination $Exe
$Contents = [Convert]::ToBase64String([IO.File]::ReadAllBytes($Exe))
$Dacl = (Get-Acl -LiteralPath $Exe).Sddl
if ((& $Exe /groups | Out-String) -notmatch 'S-1-16-4096') { throw 'Expected low integrity process.' }
Repair-StreamPathReleaseIntegrity -Path $Output
if ((& $Exe /groups | Out-String) -notmatch 'S-1-16-8192') { throw 'Expected medium integrity process.' }
if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($Exe)) -ne $Contents -or (Get-Acl -LiteralPath $Exe).Sddl -ne $Dacl) { throw 'File content or DACL changed.' }
& "$env:SystemRoot\System32\icacls.exe" $Exe /setintegritylevel L | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not label executable fixture.' }
Repair-StreamPathReleaseIntegrity -Path $Exe
Repair-StreamPathReleaseIntegrity -Path $Exe
if ((& $Exe /groups | Out-String) -notmatch 'S-1-16-8192') { throw 'Expected medium integrity executable.' }
if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($Exe)) -ne $Contents -or (Get-Acl -LiteralPath $Exe).Sddl -ne $Dacl) { throw 'File content or DACL changed.' }
function Get-AccessRules($File) {
    @((Get-Acl -LiteralPath $File).Access | ForEach-Object { "$($_.IdentityReference):$($_.FileSystemRights):$($_.AccessControlType)" } | Sort-Object) -join '|'
}
$Rules = Get-AccessRules $Exe
$CallerIntegrity = [regex]::Match((& "$env:SystemRoot\System32\whoami.exe" /groups | Out-String), 'S-1-16-\d+').Value
Publish-StreamPathReleaseRunner -Path $Exe
if ([StreamPathReleaseSecurity]::ReadLabel($Exe) -match '\(ML;') { throw 'The runner still has an explicit integrity label.' }
if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($Exe)) -ne $Contents -or (Get-AccessRules $Exe) -ne $Rules) { throw 'Runner bytes or effective access rules changed.' }
if ((& $Exe /groups | Out-String) -notmatch $CallerIntegrity) { throw 'The runner did not inherit the launcher integrity.' }
Write-Output 'Integrity fixture passed.'
''');

    final result = await runScript('integrity_fixture.ps1');
    expect(result.exitCode, 0, reason: result.output);
    expect(result.output, contains('Integrity fixture passed.'));
  }, skip: !Platform.isWindows);

  test('发布目录解压后以 Medium 运行且不修改已有共享输出目录', () async {
    fixtureFile(
      p.join('project', 'tools', 'release_directory_fixture.ps1'),
      r'''
$ErrorActionPreference = 'Stop'
$env:PSModulePath = Join-Path $PSHOME 'Modules'
Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Security\Microsoft.PowerShell.Security.psd1') -ErrorAction Stop
Import-Module (Join-Path $PSHOME 'Modules\Microsoft.PowerShell.Utility\Microsoft.PowerShell.Utility.psd1') -ErrorAction Stop
. (Join-Path $PSScriptRoot 'release_common.ps1')
Add-Type -AssemblyName System.IO.Compression.FileSystem
$Project = Split-Path $PSScriptRoot -Parent
$Root = Join-Path $Project 'build\releases'
New-Item -ItemType Directory -Path $Root -Force | Out-Null
& "$env:SystemRoot\System32\icacls.exe" $Root /setintegritylevel '(OI)(CI)L' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not label fixture root.' }
$Output = Join-Path $Root 'StreamPath.fixture'
New-Item -ItemType Directory -Path $Output | Out-Null
$Dacl = (Get-Acl -LiteralPath $Output).Sddl
Initialize-StreamPathReleaseDirectory -Path $Output -ProjectRoot $Project
if ((Get-Acl -LiteralPath $Output).Sddl -ne $Dacl) { throw 'Output DACL changed.' }
$Payload = Join-Path $Project 'payload'
New-Item -ItemType Directory -Path $Payload | Out-Null
Copy-Item -LiteralPath "$env:SystemRoot\System32\whoami.exe" -Destination (Join-Path $Payload 'probe.exe')
$Zip = Join-Path $Output 'portable.zip'
[IO.Compression.ZipFile]::CreateFromDirectory($Payload, $Zip)
$Extracted = Join-Path $Output 'portable'
[IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Extracted)
if ((& (Join-Path $Extracted 'probe.exe') /groups | Out-String) -notmatch 'S-1-16-8192') { throw 'Extracted program did not run at medium integrity.' }
$Shared = Join-Path $Project 'shared-output'
New-Item -ItemType Directory -Path $Shared | Out-Null
& "$env:SystemRoot\System32\icacls.exe" $Shared /setintegritylevel '(OI)(CI)L' | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'Could not label shared fixture.' }
Initialize-StreamPathReleaseDirectory -Path $Shared -ProjectRoot $Project
if ([StreamPathReleaseSecurity]::ReadLabel($Shared) -notmatch ';;;LW\)') { throw 'Existing shared directory label changed.' }
$NewOutput = Join-Path $Shared 'new-output'
Initialize-StreamPathReleaseDirectory -Path $NewOutput -ProjectRoot $Project
Copy-Item -LiteralPath "$env:SystemRoot\System32\whoami.exe" -Destination (Join-Path $NewOutput 'probe.exe')
if ((& (Join-Path $NewOutput 'probe.exe') /groups | Out-String) -notmatch 'S-1-16-8192') { throw 'New output inherited low integrity.' }
Write-Output 'Release directory fixture passed.'
''',
    );
    final result = await runScript('release_directory_fixture.ps1');
    expect(result.exitCode, 0, reason: result.output);
    expect(result.output, contains('Release directory fixture passed.'));
  }, skip: !Platform.isWindows);

  test('build 在项目标记缺失时失败关闭', () async {
    File(p.join(projectDir.path, 'pubspec.yaml')).deleteSync();
    final target = p.join(tempDir.path, 'outside-package');

    final result = await runScript(
      'build.ps1',
      arguments: <String>['-ValidateTargetOnly', '-Target', target],
    );

    expect(result.exitCode, isNot(0), reason: result.output);
    expect(Directory(target).existsSync(), isFalse);
  });

  for (final (name, guiFails, cliFails) in [
    ('GUI 构建失败时保留 CLI ZIP', true, false),
    ('CLI 打包失败时拒绝生成不完整的便携包', false, true),
    ('CLI 与 GUI 的文件合入便携包', false, false),
  ]) {
    test('package $name', () async {
      final guiOutput = p.join(tempDir.path, 'gui-release');
      final cliOutput = p.join(tempDir.path, 'cli-release');
      final releasePath = 'project/build/windows/x64/runner/Release';
      fixtureFile('$releasePath/streampath.exe');
      fixtureFile(
        '$releasePath/streampath-release.json',
        '{"files":[{"path":"streampath.exe"}]}',
      );
      fixtureFile(
        'project/tools/build.ps1',
        r'''
param($Mode, [switch]$SkipPackage, $Version, $BuildNumber, [switch]$SkipAnalyze)
if (!$SkipPackage -or $Version -ne '1.2.7' -or $BuildNumber -ne 1) { throw 'Unexpected GUI options.' }
''' +
            (guiFails ? 'exit 23' : 'exit 0'),
      );
      fixtureFile(
        'project/tools/package_cli.ps1',
        r'''
param($Version, $OutputDirectory, $CargoTargetDirectory, [switch]$SkipAnalyze, [switch]$PromptForVersion, [switch]$ZipOnly, [switch]$PassThru)
if (!$ZipOnly -or !$SkipAnalyze -or !$PassThru -or $Version -ne '1.0.0+1') { throw 'Unexpected CLI options.' }
''' +
            (cliFails
                ? "throw 'CLI static analysis failed.'"
                : r'''
New-Item -ItemType Directory -Path $OutputDirectory | Out-Null
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.IO.Compression
$Package = Join-Path $OutputDirectory 'cli.zip'
$Zip = [IO.Compression.ZipFile]::Open($Package,[IO.Compression.ZipArchiveMode]::Create)
try {
  foreach ($File in @('stream-path.exe','spc.exe','streampath_cli.dll','docs/README.md')) {
    $Stream = [IO.StreamWriter]::new($Zip.CreateEntry($File).Open())
    try { $Stream.Write($File) } finally { $Stream.Dispose() }
  }
} finally { $Zip.Dispose() }
Write-Output $Package
'''),
      );

      final result = await runScript(
        'package.ps1',
        arguments: [
          '-Version',
          '1.2.7',
          '-BuildNumber',
          '1',
          '-ReleaseDate',
          '20261218',
          '-OutputDirectory',
          guiOutput,
          '-CliVersion',
          '1.0.0+1',
          '-CliOutputDirectory',
          cliOutput,
          '-SkipCliAnalyze',
        ],
      );

      expect(
        result.exitCode,
        guiFails || cliFails ? 1 : 0,
        reason: result.output,
      );
      expect(
        result.output,
        contains(
          'Release results: GUI ${guiFails || cliFails ? 'Failed' : 'Succeeded'}, CLI ${cliFails ? 'Failed' : 'Succeeded'}',
        ),
      );
      if (guiFails) expect(result.output, contains('exit code 23'));
      if (cliFails) {
        expect(result.output, contains('CLI static analysis failed.'));
        expect(result.output, contains('requires a successful CLI package'));
      }
      expect(result.output, isNot(contains('StreamPath 20260809')));
      final portable = File(
        p.join(guiOutput, 'StreamPath.20261218.V1.2.7.portable.zip'),
      );
      expect(portable.existsSync(), !guiFails && !cliFails);
      expect(File(p.join(cliOutput, 'cli.zip')).existsSync(), !cliFails);
      if (portable.existsSync()) {
        final entries = ZipDecoder().decodeBytes(portable.readAsBytesSync());
        expect(
          entries.files.map((file) => file.name),
          containsAll([
            'streampath.exe',
            'stream-path.exe',
            'spc.exe',
            'streampath_cli.dll',
            'cli/docs/README.md',
            'streampath-release.json',
          ]),
        );
      }
    }, skip: !Platform.isWindows);
  }

  test('run 从真实项目根调用 Flutter', () async {
    final fakeBin = Directory(p.join(tempDir.path, 'fake-bin'))..createSync();
    final cwdFile = File(p.join(tempDir.path, 'flutter-cwd.txt'));
    File(p.join(fakeBin.path, 'flutter.cmd')).writeAsStringSync(
      '@echo off\r\ncd > "%FAKE_FLUTTER_CWD_FILE%"\r\nexit /b 0\r\n',
    );
    final pathKey = isolatedEnvironment.keys.firstWhere(
      (key) => key.toLowerCase() == 'path',
      orElse: () => 'Path',
    );
    final environment = <String, String>{
      ...isolatedEnvironment,
      pathKey:
          '${fakeBin.path}${Platform.isWindows ? ';' : ':'}'
          '${isolatedEnvironment[pathKey] ?? ''}',
      'FAKE_FLUTTER_CWD_FILE': cwdFile.path,
    };

    final result = await runScript(
      'run.ps1',
      inputLines: const <String>['1'],
      environment: environment,
    );

    expect(result.exitCode, 0, reason: result.output);
    expect(cwdFile.readAsStringSync().trim(), projectDir.path);
  });

  test('ISO Phase 1 Benchmark 排除预热并输出固定统计口径', () async {
    final archiveRoot = Directory(p.join(tempDir.path, 'iso_benchmarks'))
      ..createSync();
    for (var run = 1; run <= 6; run++) {
      final archive = Directory(
        p.join(archiveRoot.path, 'iso_${run.toString().padLeft(2, '0')}'),
      )..createSync();
      File(p.join(archive.path, 'iso-performance.json')).writeAsStringSync(
        jsonEncode({
          'version': 1,
          'status': 'complete',
          'timings': {
            'openToProbeMs': run,
            'probeToTitlesMs': run,
            'selectionToLoopbackReadyMs': run,
            'selectionToStablePlaybackMs': run,
            'mpvLaunchToStablePlaybackMs': run,
          },
          'seekRecoveryMs': [run * 10],
          'titleSwitchGapMs': [run * 20],
        }),
      );
      File(p.join(archive.path, 'iso-bridge-metrics.json')).writeAsStringSync(
        jsonEncode({
          'version': 2,
          'network': {
            'requestCount': run,
            'redirectCount': 0,
            'redirectResolveCount': 0,
            'resolvedUrlReuseCount': run,
            'responseHeaderLatencyUsTotal': run,
            'responseBodyActiveUsTotal': run,
            'remoteBodyBytes': run,
            'probeBodyBytes': 1,
            'activeRequestPeak': 1,
          },
          'cache': {
            'foregroundFetchBytes': run,
            'prefetchFetchBytes': run,
            'consumerBytesDelivered': run,
            'cacheHitCount': run,
            'cacheMissCount': run,
            'prefetchHitCount': run,
            'prefetchUnusedBytes': run,
            'cancelledForegroundBytes': 0,
            'cancelledPrefetchBytes': 0,
            'evictionCount': run,
            'refetchCount': run,
          },
          'bluray': {
            'contextCreateCount': run,
            'contextCreateUsTotal': run,
            'titleEnumerationUs': run,
            'mediaGetCount': run,
          },
          'bridge': {'final': true},
        }),
      );
    }
    final output = p.join(tempDir.path, 'benchmark-report.json');
    List<String> benchmarkArguments(String mode) => <String>[
      '-ArchiveRoot',
      archiveRoot.path,
      '-Mode',
      mode,
      '-MachineProfile',
      'machine-a',
      '-SampleId',
      'sample-a',
      '-MpvProfile',
      'mpv-a',
      '-NetworkProfile',
      'lan-webdav',
      '-NetworkShaping',
      'none',
      '-OutputPath',
      output,
    ];

    final result = await runScript(
      'benchmark_iso_phase1.ps1',
      arguments: <String>[
        '-ArchiveRoot',
        archiveRoot.path,
        '-Mode',
        'Cold',
        '-MachineProfile',
        'machine-a',
        '-SampleId',
        'sample-a',
        '-MpvProfile',
        'mpv-a',
        '-NetworkProfile',
        'lan-webdav',
        '-NetworkShaping',
        'none',
        '-OutputPath',
        output,
      ],
    );

    expect(result.exitCode, 0, reason: result.output);
    final reportText = File(output).readAsStringSync();
    final report = jsonDecode(reportText) as Map<String, dynamic>;
    final statistics = report['statistics'] as Map<String, dynamic>;
    final openToProbe = statistics['openToProbeMs'] as Map<String, dynamic>;
    expect(report['runCount'], 5);
    expect(report['warmupExcluded'], 1);
    expect(report['measuredRunCount'], 4);
    expect(openToProbe['median'], 4.5);
    expect(openToProbe['p95'], 6);
    expect(
      statistics.containsKey('blurayPersistentContextReuseCount'),
      isFalse,
    );
    expect(reportText, isNot(contains(archiveRoot.path)));

    for (var run = 1; run <= 6; run++) {
      final metricsFile = File(
        p.join(
          archiveRoot.path,
          'iso_${run.toString().padLeft(2, '0')}',
          'iso-bridge-metrics.json',
        ),
      );
      final metrics =
          jsonDecode(metricsFile.readAsStringSync()) as Map<String, dynamic>;
      (metrics['bluray']
              as Map<String, dynamic>)['persistentContextReuseCount'] =
          run;
      metrics['metadataNetwork'] = {
        'requestCount': run,
        'responseHeaderLatencyUsTotal': run,
        'remoteBodyBytes': run,
      };
      metrics['playbackNetwork'] = {
        'requestCount': run,
        'responseHeaderLatencyUsTotal': run,
        'remoteBodyBytes': run,
      };
      metrics['metadataCache'] = {
        'requestCount': run,
        'foregroundFetchBytes': run,
        'consumerBytesDelivered': run,
        'cacheHitCount': run,
        'cacheMissCount': run,
        'evictionCount': run,
        'refetchCount': run,
        'capacityBytes': 64 * 1024 * 1024,
        'blockBytes': 256 * 1024,
        'retainedBytes': 16 * 1024 * 1024,
      };
      metrics['playbackCache'] = {
        'requestCount': run,
        'foregroundFetchBytes': run,
        'consumerBytesDelivered': run,
        'cacheHitCount': run,
        'cacheMissCount': run,
        'evictionCount': run,
        'refetchCount': run,
        'capacityBytes': 64 * 1024 * 1024,
        'blockBytes': 256 * 1024,
      };
      metricsFile.writeAsStringSync(jsonEncode(metrics));
    }
    final currentMetrics = await runScript(
      'benchmark_iso_phase1.ps1',
      arguments: <String>[
        '-ArchiveRoot',
        archiveRoot.path,
        '-Mode',
        'Cold',
        '-MachineProfile',
        'machine-a',
        '-SampleId',
        'sample-a',
        '-MpvProfile',
        'mpv-a',
        '-NetworkProfile',
        'lan-webdav',
        '-NetworkShaping',
        'none',
        '-OutputPath',
        output,
      ],
    );
    expect(currentMetrics.exitCode, 0, reason: currentMetrics.output);
    final currentReport =
        jsonDecode(File(output).readAsStringSync()) as Map<String, dynamic>;
    final currentStatistics =
        currentReport['statistics'] as Map<String, dynamic>;
    final persistentReuse =
        currentStatistics['blurayPersistentContextReuseCount']
            as Map<String, dynamic>;
    expect(persistentReuse['median'], 4.5);
    expect(persistentReuse['p95'], 6);
    final metadataRequests =
        currentStatistics['metadataCacheRequestCount'] as Map<String, dynamic>;
    expect(metadataRequests['median'], 4.5);
    expect(metadataRequests['p95'], 6);
    final playbackRequests =
        currentStatistics['playbackCacheRequestCount'] as Map<String, dynamic>;
    expect(playbackRequests['median'], 4.5);
    expect(playbackRequests['p95'], 6);

    for (var run = 1; run <= 6; run++) {
      final metricsFile = File(
        p.join(
          archiveRoot.path,
          'iso_${run.toString().padLeft(2, '0')}',
          'iso-bridge-metrics.json',
        ),
      );
      final metrics =
          jsonDecode(metricsFile.readAsStringSync()) as Map<String, dynamic>;
      (metrics['bluray'] as Map<String, dynamic>)['structureCacheHit'] =
          run >= 3;
      metricsFile.writeAsStringSync(jsonEncode(metrics));
    }
    final warmMetrics = await runScript(
      'benchmark_iso_phase1.ps1',
      arguments: <String>[
        '-ArchiveRoot',
        archiveRoot.path,
        '-Mode',
        'Warm',
        '-MachineProfile',
        'machine-a',
        '-SampleId',
        'sample-a',
        '-MpvProfile',
        'mpv-a',
        '-NetworkProfile',
        'lan-webdav',
        '-NetworkShaping',
        'none',
        '-OutputPath',
        output,
      ],
    );
    expect(warmMetrics.exitCode, 0, reason: warmMetrics.output);
    final warmReport =
        jsonDecode(File(output).readAsStringSync()) as Map<String, dynamic>;
    final structureCache = warmReport['structureCache'] as Map<String, dynamic>;
    expect(structureCache['hits'], 4);
    expect(structureCache['misses'], 0);
    expect(structureCache['hitRate'], 1);
    final structureLatestMetrics = File(
      p.join(archiveRoot.path, 'iso_06', 'iso-bridge-metrics.json'),
    );
    final structureLatest =
        jsonDecode(structureLatestMetrics.readAsStringSync())
            as Map<String, dynamic>;
    (structureLatest['bluray'] as Map<String, dynamic>).remove(
      'structureCacheHit',
    );
    structureLatestMetrics.writeAsStringSync(jsonEncode(structureLatest));
    final mixedStructureCache = await runScript(
      'benchmark_iso_phase1.ps1',
      arguments: benchmarkArguments('Warm'),
    );
    expect(mixedStructureCache.exitCode, isNot(0));
    expect(
      mixedStructureCache.output,
      contains(
        'structureCacheHit must be present in every selected run or absent',
      ),
    );
    (structureLatest['bluray'] as Map<String, dynamic>)['structureCacheHit'] =
        false;
    structureLatestMetrics.writeAsStringSync(jsonEncode(structureLatest));
    final warmMiss = await runScript(
      'benchmark_iso_phase1.ps1',
      arguments: benchmarkArguments('Warm'),
    );
    expect(warmMiss.exitCode, isNot(0));
    expect(
      warmMiss.output,
      contains('Every measured Warm run must report structureCacheHit=true'),
    );
    for (var run = 1; run <= 6; run++) {
      final metricsFile = File(
        p.join(
          archiveRoot.path,
          'iso_${run.toString().padLeft(2, '0')}',
          'iso-bridge-metrics.json',
        ),
      );
      final metrics =
          jsonDecode(metricsFile.readAsStringSync()) as Map<String, dynamic>;
      (metrics['bluray'] as Map<String, dynamic>).remove('structureCacheHit');
      metricsFile.writeAsStringSync(jsonEncode(metrics));
    }

    final latestMetrics = File(
      p.join(archiveRoot.path, 'iso_06', 'iso-bridge-metrics.json'),
    );
    final mixedMetrics =
        jsonDecode(latestMetrics.readAsStringSync()) as Map<String, dynamic>;
    (mixedMetrics['bluray'] as Map<String, dynamic>).remove(
      'persistentContextReuseCount',
    );
    latestMetrics.writeAsStringSync(jsonEncode(mixedMetrics));
    final mixed = await runScript(
      'benchmark_iso_phase1.ps1',
      arguments: <String>[
        '-ArchiveRoot',
        archiveRoot.path,
        '-Mode',
        'Cold',
        '-MachineProfile',
        'machine-a',
        '-SampleId',
        'sample-a',
        '-MpvProfile',
        'mpv-a',
        '-NetworkProfile',
        'lan-webdav',
        '-NetworkShaping',
        'none',
        '-OutputPath',
        output,
      ],
    );
    expect(mixed.exitCode, isNot(0));
    expect(
      mixed.output,
      contains('must be present in every selected run or absent'),
    );

    (mixedMetrics['bluray']
            as Map<String, dynamic>)['persistentContextReuseCount'] =
        6;
    latestMetrics.writeAsStringSync(jsonEncode(mixedMetrics));
    final incompleteMetrics =
        jsonDecode(latestMetrics.readAsStringSync()) as Map<String, dynamic>;
    (incompleteMetrics['bridge'] as Map<String, dynamic>)['final'] = false;
    latestMetrics.writeAsStringSync(jsonEncode(incompleteMetrics));
    final incomplete = await runScript(
      'benchmark_iso_phase1.ps1',
      arguments: <String>[
        '-ArchiveRoot',
        archiveRoot.path,
        '-Mode',
        'Cold',
        '-MachineProfile',
        'machine-a',
        '-SampleId',
        'sample-a',
        '-MpvProfile',
        'mpv-a',
        '-NetworkProfile',
        'lan-webdav',
        '-NetworkShaping',
        'none',
        '-OutputPath',
        output,
      ],
    );
    expect(incomplete.exitCode, isNot(0));
    expect(incomplete.output, contains('Final native metrics are required'));
  });

  test('ISO Phase 4 配对汇总执行 Seek 双门禁并拒绝错位或混合 schema', () async {
    final baselineRoot = Directory(p.join(tempDir.path, 'phase4-baseline'))
      ..createSync();
    final candidateRoot = Directory(p.join(tempDir.path, 'phase4-candidate'))
      ..createSync();

    void writeRun(Directory root, int run, {required bool candidate}) {
      final archive = Directory(
        p.join(root.path, 'iso_${run.toString().padLeft(2, '0')}'),
      )..createSync();
      final recovery = candidate ? 8000 : 9000;
      File(p.join(archive.path, 'iso-performance.json')).writeAsStringSync(
        jsonEncode({
          'version': 1,
          'status': 'complete',
          'seekRecoveryMs': [recovery],
          'seekSamples': [
            {
              'playlist': '00001',
              'startPositionMs': 700000,
              'endPositionMs': candidate ? 700100 : 700200,
              'recoveryMs': recovery,
            },
          ],
          'titleSwitchGapMs': const <int>[],
          'pausedForCacheCount': candidate ? 0 : 1,
          'pausedForCacheDurationMs': candidate ? 0 : 100,
          'cachePlan': {
            'bridgeBytes': 32 * 1024 * 1024,
            'titles': [
              {
                'playlist': '00001',
                'bitrateMbps': 100.0,
                'mpvMaxBytes': 128 * 1024 * 1024,
                'totalBudgetBytes': 160 * 1024 * 1024,
              },
            ],
          },
        }),
      );
      File(p.join(archive.path, 'iso-bridge-metrics.json')).writeAsStringSync(
        jsonEncode({
          'version': 2,
          'network': {
            'requestCount': 100,
            'remoteBodyBytes': 100000000,
            'activeRequestPeak': candidate ? 3 : 2,
            'remoteTransferWallClockUs': candidate ? 800000 : 1000000,
            'concurrentTransferWallClockUs': candidate ? 300000 : 0,
            'requestContextCreatedCount': 100,
            'requestContextClosedCount': 100,
            'requestContextLive': 0,
          },
          'cache': {
            'prefetchFetchBytes': 80000000,
            'prefetchUnusedBytes': 1000,
            'cancelledPrefetchBytes': 1000,
            'prefetchActivePeak': candidate ? 2 : 1,
            'prefetchOverlapCount': candidate ? 3 : 0,
            'prefetchPendingGapUsTotal': candidate ? 40 : 100,
            'prefetchPendingGapUsMax': candidate ? 20 : 50,
            'prefetchInFlightBytesPeak': candidate
                ? 32 * 1024 * 1024
                : 16 * 1024 * 1024,
            'prefetchHitBytes': 60000000,
            'prefetchConcurrentWallClockUs': candidate ? 250000 : 0,
          },
          'bluray': {'persistentContextReuseCount': 10},
          'bridge': {'final': true},
          'cacheCapacityBytes': 64 * 1024 * 1024,
        }),
      );
    }

    for (var run = 1; run <= 6; run++) {
      writeRun(baselineRoot, run, candidate: false);
      writeRun(candidateRoot, run, candidate: true);
    }
    final output = p.join(tempDir.path, 'phase4-report.json');
    final arguments = <String>[
      '-BaselineArchiveRoot',
      baselineRoot.path,
      '-CandidateArchiveRoot',
      candidateRoot.path,
      '-NetworkKind',
      'Controlled',
      '-OrderPattern',
      'AlternatingBaselineFirst',
      '-MachineProfile',
      'machine-a',
      '-SampleId',
      'sample-a',
      '-MpvProfile',
      'mpv-a',
      '-NetworkProfile',
      'high-ttfb',
      '-NetworkShaping',
      '100ms',
      '-OutputPath',
      output,
    ];

    final passed = await runScript(
      'benchmark_iso_phase4.ps1',
      arguments: arguments,
    );
    expect(passed.exitCode, 0, reason: passed.output);
    final reportText = File(output).readAsStringSync();
    final report = jsonDecode(reportText) as Map<String, dynamic>;
    expect(report['adoptable'], isTrue);
    expect(
      (report['gates']
          as Map<String, dynamic>)['baselineEntryConditionSatisfied'],
      isTrue,
    );
    expect(report['measuredRunCount'], 5);
    expect(reportText, isNot(contains(baselineRoot.path)));
    expect(reportText, isNot(contains(candidateRoot.path)));

    final latestSummary = File(
      p.join(candidateRoot.path, 'iso_06', 'iso-performance.json'),
    );
    final mismatched =
        jsonDecode(latestSummary.readAsStringSync()) as Map<String, dynamic>;
    ((mismatched['seekSamples'] as List).first
            as Map<String, dynamic>)['startPositionMs'] =
        700001;
    latestSummary.writeAsStringSync(jsonEncode(mismatched));
    final mismatch = await runScript(
      'benchmark_iso_phase4.ps1',
      arguments: arguments,
    );
    expect(mismatch.exitCode, isNot(0));
    expect(mismatch.output, contains('targets a different position'));

    ((mismatched['seekSamples'] as List).first
            as Map<String, dynamic>)['startPositionMs'] =
        700000;
    latestSummary.writeAsStringSync(jsonEncode(mismatched));
    final latestMetrics = File(
      p.join(candidateRoot.path, 'iso_06', 'iso-bridge-metrics.json'),
    );
    final mixed =
        jsonDecode(latestMetrics.readAsStringSync()) as Map<String, dynamic>;
    (mixed['cache'] as Map<String, dynamic>).remove('prefetchHitBytes');
    latestMetrics.writeAsStringSync(jsonEncode(mixed));
    final mixedSchema = await runScript(
      'benchmark_iso_phase4.ps1',
      arguments: arguments,
    );
    expect(mixedSchema.exitCode, isNot(0));
    expect(mixedSchema.output, contains('mixes schemas'));

    latestMetrics.writeAsStringSync(
      jsonEncode({
        ...mixed,
        'cache': {
          ...(mixed['cache'] as Map<String, dynamic>),
          'prefetchHitBytes': 60000000,
        },
      }),
    );
    for (final root in [baselineRoot, candidateRoot]) {
      for (var run = 1; run <= 6; run++) {
        final summaryFile = File(
          p.join(
            root.path,
            'iso_${run.toString().padLeft(2, '0')}',
            'iso-performance.json',
          ),
        );
        final summary =
            jsonDecode(summaryFile.readAsStringSync()) as Map<String, dynamic>;
        ((((summary['cachePlan'] as Map<String, dynamic>)['titles'] as List)
                    .first)
                as Map<String, dynamic>)['bitrateMbps'] =
            1000.0;
        summaryFile.writeAsStringSync(jsonEncode(summary));
      }
    }
    final noEntrySignal = await runScript(
      'benchmark_iso_phase4.ps1',
      arguments: arguments,
    );
    expect(noEntrySignal.exitCode, isNot(0));
    expect(noEntrySignal.output, contains('failed one or more adoption gates'));
  });

  test('cleanup 默认只清理项目数据并保留学习数据', () async {
    final expectedRuntime = fixtureFile(
      p.join('project', 'stream_path_data', 'cache', 'mpv.log'),
    );
    final learning = fixtureFile(
      p.join(
        'project',
        'stream_path_data',
        'cache',
        'cache_intelligence_learning.json',
      ),
    );
    final wrongRuntime = fixtureFile(
      p.join('project', 'tools', 'stream_path_data', 'cache', 'mpv.log'),
    );

    final result = await runScript('cleanup.ps1');

    expect(result.exitCode, 0, reason: result.output);
    expect(expectedRuntime.existsSync(), isFalse);
    expect(learning.existsSync(), isTrue);
    expect(wrongRuntime.existsSync(), isTrue);
  });

  test('cleanup 指定测试目录时不扫描隔离环境中的旧用户路径', () async {
    final dataDir = Directory(p.join(tempDir.path, 'explicit-data'));
    final runtime = fixtureFile(p.join('explicit-data', 'cache', 'mpv.log'));
    final learning = fixtureFile(
      p.join('explicit-data', 'cache', 'cache_intelligence_learning.json'),
    );
    final legacy = File(
      p.join(
        isolatedEnvironment['APPDATA']!,
        'com.streampath',
        'streampath',
        'streampath.db',
      ),
    );
    legacy.parent.createSync(recursive: true);
    legacy.writeAsStringSync('legacy-sentinel');

    final result = await runScript(
      'cleanup.ps1',
      arguments: <String>['-DataDir', dataDir.path],
    );

    expect(result.exitCode, 0, reason: result.output);
    expect(runtime.existsSync(), isFalse);
    expect(learning.existsSync(), isTrue);
    expect(legacy.existsSync(), isTrue);
  });

  test('cleanup 拒绝数据目录祖先中的重解析点', () async {
    final realParent = Directory(p.join(tempDir.path, 'real-parent'))
      ..createSync();
    final dataDir = Directory(p.join(realParent.path, 'data'));
    final runtime = fixtureFile(
      p.join('real-parent', 'data', 'cache', 'mpv.log'),
    );
    final junction = p.join(tempDir.path, 'junction-parent');
    await createJunction(junction, realParent.path);

    final result = await runScript(
      'cleanup.ps1',
      arguments: <String>[
        '-DataDir',
        p.join(junction, p.basename(dataDir.path)),
      ],
    );

    expect(result.exitCode, isNot(0), reason: result.output);
    expect(result.output, contains('重解析点'));
    expect(runtime.existsSync(), isTrue);
  });

  test('cleanup 拒绝递归删除包含重解析点的候选目录', () async {
    final dataDir = Directory(p.join(tempDir.path, 'nested-data'))
      ..createSync();
    final candidate = Directory(p.join(dataDir.path, 'directory_cache'))
      ..createSync();
    final external = Directory(p.join(tempDir.path, 'external-cache'))
      ..createSync();
    final sentinel = File(p.join(external.path, 'keep.txt'))
      ..writeAsStringSync('keep');
    await createJunction(
      p.join(candidate.path, 'external-link'),
      external.path,
    );

    final result = await runScript(
      'cleanup.ps1',
      arguments: <String>['-DataDir', dataDir.path],
    );

    expect(result.exitCode, isNot(0), reason: result.output);
    expect(result.output, contains('重解析点'));
    expect(sentinel.existsSync(), isTrue);
  });
}
