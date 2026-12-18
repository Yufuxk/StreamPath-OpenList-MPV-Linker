param(
    [string]$OutputDirectory,
    [string]$Version,
    [int]$BuildNumber,
    [string]$ReleaseDate,
    [switch]$SkipAnalyze,
    # 兼容旧调用，GUI 打包流程不执行测试。
    [switch]$SkipTest,
    [string]$CliOutputDirectory,
    [string]$CliVersion,
    [string]$CargoTargetDirectory,
    [switch]$SkipCliAnalyze
)

$ErrorActionPreference = 'Stop'

function New-StreamPathGuiRelease {
    $ProjectRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $PSScriptRoot 'release_common.ps1')
    $Options = Read-StreamPathReleaseOptions $ProjectRoot $Version $BuildNumber $ReleaseDate

    if (-not $OutputDirectory) {
        $DefaultOutput = Join-Path $ProjectRoot "build\releases\StreamPath.$($Options.Date).V$($Options.Version.Display)"
        $OutputDirectory = Read-Host "GUI ZIP output directory [$DefaultOutput]"
        if (-not $OutputDirectory) { $OutputDirectory = $DefaultOutput }
    }
    $OutputDirectory = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($OutputDirectory.Trim().Trim('"')))
    $Source = Join-Path $ProjectRoot 'build\windows\x64\runner\Release'
    if ($OutputDirectory -eq $Source -or $OutputDirectory.StartsWith($Source + '\', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'ZIP output directory must be outside the build output.'
    }
    $AssetName = "StreamPath.$($Options.Date).V$($Options.Version.Display).portable.zip"
    $AssetPath = Join-Path $OutputDirectory $AssetName
    if (Test-Path -LiteralPath $AssetPath) { throw "Release asset already exists: $AssetPath" }
    Initialize-StreamPathReleaseDirectory -Path $OutputDirectory -ProjectRoot $ProjectRoot
    & (Join-Path $PSScriptRoot 'build.ps1') -Mode release -SkipPackage -Version $Options.Version.Name -BuildNumber $Options.Version.Build -SkipAnalyze:$SkipAnalyze
    if ($LASTEXITCODE -ne 0) { throw "GUI build failed (exit code $LASTEXITCODE)." }

    # 只将程序清单拥有的文件写入 ZIP。
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Archive = [System.IO.Compression.ZipFile]::Open($AssetPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $Manifest = Get-Content -LiteralPath (Join-Path $Source 'streampath-release.json') -Raw -Encoding utf8 | ConvertFrom-Json
        foreach ($Name in @($Manifest.files.path) + @('streampath-release.json')) {
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Archive, (Join-Path $Source $Name), $Name) | Out-Null
        }
    } finally { $Archive.Dispose() }
    Write-StreamPathReleaseMetadata $OutputDirectory $Options $AssetPath 'portable'
    Write-Host "Release ZIP: $AssetPath" -ForegroundColor Green
    Write-Host 'Upload the asset and StreamPath.release.json to the same GitHub Release.'
}

$Results = [ordered]@{}
foreach ($Product in 'GUI', 'CLI') {
    Write-Host "=== StreamPath $Product Release ===" -ForegroundColor Cyan
    try {
        if ($Product -eq 'GUI') {
            New-StreamPathGuiRelease
        } else {
            $CliOptions = @{
                Version = $CliVersion
                OutputDirectory = $CliOutputDirectory
                CargoTargetDirectory = $CargoTargetDirectory
                SkipAnalyze = $SkipCliAnalyze
                PromptForVersion = $true
                ZipOnly = $true
            }
            & (Join-Path $PSScriptRoot 'package_cli.ps1') @CliOptions
        }
        $Results[$Product] = 'Succeeded'
    } catch {
        $Results[$Product] = 'Failed'
        Write-Host "$Product release failed: $($_.Exception.Message)" -ForegroundColor Red
    }
}

Write-Host "Release results: GUI $($Results.GUI), CLI $($Results.CLI)"
if ($Results.Values -contains 'Failed') { exit 1 }
