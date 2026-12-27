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
    [switch]$IncludeMcp,
    [string]$McpCargoTargetDirectory,
    [string]$PrebuiltCliArchive,
    [switch]$UseExistingGuiBuild,
    [switch]$SkipCliAnalyze
)

$ErrorActionPreference = 'Stop'

function New-StreamPathGuiRelease {
    param([string]$CliArchivePath)
    if (-not $CliArchivePath) { throw 'The portable release requires a successful CLI package.' }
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
    if (-not $UseExistingGuiBuild) {
        & (Join-Path $PSScriptRoot 'build.ps1') -Mode release -SkipPackage -Version $Options.Version.Name -BuildNumber $Options.Version.Build -SkipAnalyze:$SkipAnalyze
        if ($LASTEXITCODE -ne 0) { throw "GUI build failed (exit code $LASTEXITCODE)." }
    }

    # 便携包的程序清单同时记录本次构建的 GUI 和 CLI。
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Manifest = Get-Content -LiteralPath (Join-Path $Source 'streampath-release.json') -Raw -Encoding utf8 | ConvertFrom-Json
    if ($UseExistingGuiBuild) {
        if ($Manifest.version -ne $Options.Version.Name -or $Manifest.build -ne $Options.Version.Build) {
            throw 'Existing GUI build does not match the requested version and build number.'
        }
        foreach ($Entry in $Manifest.files) {
            $File = Get-Item -LiteralPath (Join-Path $Source $Entry.path)
            if ($File.Length -ne $Entry.size -or (Get-FileHash -LiteralPath $File.FullName).Hash -ne $Entry.sha256) {
                throw "Existing GUI build failed its program manifest check: $($Entry.path)"
            }
        }
    }
    $CliBinaries = @('stream-path.exe', 'spc.exe', 'streampath_cli.dll', 'streampath-mcp.exe')
    $Manifest.files = @($Manifest.files | Where-Object { $_.path.Split('/')[0] -notin ($CliBinaries + @('cli', 'mcp')) })
    $CliArchive = [System.IO.Compression.ZipFile]::OpenRead($CliArchivePath)
    try {
        $Archive = [System.IO.Compression.ZipFile]::Open($AssetPath, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($Name in $Manifest.files.path) {
                [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Archive, (Join-Path $Source $Name), $Name) | Out-Null
            }
            $CliFiles = @(foreach ($Entry in $CliArchive.Entries) {
                if (-not $Entry.Name) { continue }
                $Name = $Entry.FullName.Replace('\', '/')
                if ($Name -notin $CliBinaries -and -not $Name.StartsWith('mcp/')) { $Name = "cli/$Name" }
                $InputStream = $Entry.Open()
                try { $Hash = (Get-FileHash -InputStream $InputStream -Algorithm SHA256).Hash.ToLowerInvariant() }
                finally { $InputStream.Dispose() }
                $OutputStream = $Archive.CreateEntry($Name).Open()
                try {
                    $InputStream = $Entry.Open()
                    try { $InputStream.CopyTo($OutputStream) }
                    finally { $InputStream.Dispose() }
                } finally { $OutputStream.Dispose() }
                [ordered]@{ path = $Name; size = $Entry.Length; sha256 = $Hash }
            })
            $Manifest.files += $CliFiles
            $Writer = [IO.StreamWriter]::new($Archive.CreateEntry('streampath-release.json').Open(), [Text.UTF8Encoding]::new($false))
            try { $Writer.Write(($Manifest | ConvertTo-Json -Depth 6)) }
            finally { $Writer.Dispose() }
        } finally { $Archive.Dispose() }
    } catch {
        if (Test-Path -LiteralPath $AssetPath) { Remove-Item -LiteralPath $AssetPath }
        throw
    } finally { $CliArchive.Dispose() }
    Write-StreamPathReleaseMetadata $OutputDirectory $Options $AssetPath 'portable'
    Write-Host "Release ZIP: $AssetPath" -ForegroundColor Green
    Write-Host 'Upload the asset and StreamPath.release.json to the same GitHub Release.'
}

$Results = [ordered]@{}
$CliArchivePath = $null
foreach ($Product in 'CLI', 'GUI') {
    Write-Host "=== StreamPath $Product Release ===" -ForegroundColor Cyan
    try {
        if ($Product -eq 'GUI') {
            New-StreamPathGuiRelease -CliArchivePath $CliArchivePath
        } elseif ($PrebuiltCliArchive) {
            $CliArchivePath = (Resolve-Path -LiteralPath $PrebuiltCliArchive).ProviderPath
            Write-Host "Using CLI ZIP: $CliArchivePath"
        } else {
            $CliOptions = @{
                Version = $CliVersion
                OutputDirectory = $CliOutputDirectory
                CargoTargetDirectory = $CargoTargetDirectory
                SkipAnalyze = $SkipCliAnalyze
                IncludeMcp = $IncludeMcp
                McpCargoTargetDirectory = $McpCargoTargetDirectory
                PromptForVersion = $true
                ZipOnly = $true
                PassThru = $true
            }
            $CliArchivePath = & (Join-Path $PSScriptRoot 'package_cli.ps1') @CliOptions
        }
        $Results[$Product] = 'Succeeded'
    } catch {
        $Results[$Product] = 'Failed'
        Write-Host "$Product release failed: $($_.Exception.Message)" -ForegroundColor Red
    }
}

Write-Host "Release results: GUI $($Results.GUI), CLI $($Results.CLI)"
if ($Results.Values -contains 'Failed') { exit 1 }
