param(
    [string]$OutputDirectory,
    [string]$CargoTargetDirectory,
    [string]$Version,
    [switch]$PromptForVersion,
    [switch]$ZipOnly,
    [switch]$SkipAnalyze,
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path $PSScriptRoot -Parent
$CliRoot = Join-Path $ProjectRoot 'cli'
$Target = 'x86_64-pc-windows-msvc'
$Manifest = Join-Path $CliRoot 'Cargo.toml'
$DefaultVersion = (Select-String -LiteralPath $Manifest -Pattern '^version = "([^"]+)"').Matches[0].Groups[1].Value
if ($PromptForVersion -and -not $Version) {
    $Version = Read-Host "CLI version [$DefaultVersion]"
}
if (-not $Version) { $Version = $DefaultVersion }
$Number = '(?:0|[1-9][0-9]*)'
$Identifier = '(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
if ($Version -cnotmatch "\A$Number\.$Number\.$Number(?:-$Identifier(?:\.$Identifier)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z") {
    throw 'CLI version must be a SemVer version, for example 1.0.0 or 1.0.0-rc.1.'
}
if (-not $OutputDirectory) {
    $DefaultOutput = Join-Path $ProjectRoot "build\releases\StreamPath.CLI.$Version"
    $OutputDirectory = Read-Host "CLI ZIP output directory [$DefaultOutput]"
    if (-not $OutputDirectory) { $OutputDirectory = $DefaultOutput }
}
$OutputDirectory = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($OutputDirectory.Trim().Trim('"')))
if (Test-Path -LiteralPath $OutputDirectory) {
    throw 'Choose a new output directory for the CLI package.'
}
if ($CargoTargetDirectory) {
    $CargoTargetDirectory = [IO.Path]::GetFullPath($CargoTargetDirectory)
}

$PreviousVersion = $env:STREAMPATH_CLI_VERSION
$PreviousTarget = $env:CARGO_TARGET_DIR
Push-Location $CliRoot
try {
    if ($CargoTargetDirectory) { $env:CARGO_TARGET_DIR = $CargoTargetDirectory }
    # 只为本次发布覆盖版本，保留 Cargo 清单与锁文件。
    $env:STREAMPATH_CLI_VERSION = $Version
    if (-not $SkipAnalyze) {
        cargo clippy --locked --release --target $Target --features shared-cli --all-targets -- -D warnings
        if ($LASTEXITCODE -ne 0) { throw 'CLI static analysis failed.' }
    }
    cargo build --locked --release --target $Target --features shared-cli
    if ($LASTEXITCODE -ne 0) { throw 'The CLI Release build failed.' }
    $CargoJson = cargo metadata --locked --format-version 1 --filter-platform $Target --features shared-cli
    if ($LASTEXITCODE -ne 0) { throw 'Could not read the locked Cargo dependencies.' }
    $Metadata = $CargoJson | ConvertFrom-Json
} finally {
    $env:STREAMPATH_CLI_VERSION = $PreviousVersion
    $env:CARGO_TARGET_DIR = $PreviousTarget
    Pop-Location
}
$Package = $Metadata.packages | Where-Object { $_.id -eq $Metadata.resolve.root }
$Built = Join-Path $Metadata.target_directory "$Target/release"
$Payload = Join-Path $OutputDirectory 'payload'
$null = New-Item -ItemType Directory -Path $Payload
try {
    $Docs = Join-Path $Payload 'docs'
    $Licenses = Join-Path $Payload 'licenses'
    $null = New-Item -ItemType Directory -Path $Docs, $Licenses
    foreach ($Name in @('stream-path.exe', 'spc.exe', 'streampath_cli.dll')) {
        Copy-Item -LiteralPath (Join-Path $Built $Name) -Destination $Payload
    }
    Copy-Item -Path (Join-Path $ProjectRoot 'docs/cli/*.md') -Destination $Docs
    Copy-Item -LiteralPath (Join-Path $ProjectRoot 'contracts/cli/contract.schema.json') -Destination $Docs

    $Resolved = @{}
    foreach ($Node in $Metadata.resolve.nodes) { $Resolved[$Node.id] = $true }
    $Dependencies = foreach ($Dependency in ($Metadata.packages | Sort-Object name, version)) {
        if ($Dependency.id -eq $Package.id -or !$Resolved.ContainsKey($Dependency.id)) { continue }
        $Source = Split-Path $Dependency.manifest_path -Parent
        $Files = @(Get-ChildItem -LiteralPath $Source -File | Where-Object {
            $_.Name -match '^(LICEN[CS]E|COPYING|NOTICE|UNLICENSE)([._-]|$)'
        })
        $Reported = $Dependency.license_file
        if ($Reported) {
            $Files += Get-Item -LiteralPath (Join-Path $Source $Reported)
        }
        $Files = $Files | Sort-Object FullName -Unique
        $Folder = "$($Dependency.name)-$($Dependency.version)"
        if ($Files) {
            $Destination = New-Item -ItemType Directory -Path (Join-Path $Licenses $Folder)
            $Files | Copy-Item -Destination $Destination.FullName
        }
        [PSCustomObject]@{
            name = $Dependency.name
            version = $Dependency.version
            license = $Dependency.license
            repository = $Dependency.repository
            licenseFiles = @($Files | ForEach-Object { "licenses/$Folder/$($_.Name)" })
        }
    }
    $Dependencies | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $Payload 'dependencies.json') -Encoding utf8
    $Refs = @{}
    $AppRef = "pkg:cargo/$($Package.name)@$Version"
    $Refs[$Package.id] = $AppRef
    $Components = foreach ($Dependency in $Metadata.packages) {
        if ($Dependency.id -eq $Package.id -or !$Resolved.ContainsKey($Dependency.id)) { continue }
        $Ref = "pkg:cargo/$($Dependency.name)@$($Dependency.version)"
        $Refs[$Dependency.id] = $Ref
        $Component = @{
            type = 'library'; name = $Dependency.name; version = $Dependency.version
            'bom-ref' = $Ref; purl = $Ref
        }
        if ($Dependency.license) { $Component.licenses = @(@{ expression = $Dependency.license }) }
        $Component
    }
    $Graph = foreach ($Node in $Metadata.resolve.nodes) {
        if (!$Refs.ContainsKey($Node.id)) { continue }
        @{
            ref = $Refs[$Node.id]
            dependsOn = @($Node.dependencies | Where-Object { $Refs.ContainsKey($_) } |
                ForEach-Object { $Refs[$_] } | Sort-Object -Unique)
        }
    }
    @{
        bomFormat = 'CycloneDX'; specVersion = '1.5'; version = 1
        metadata = @{ component = @{ type = 'application'; name = $Package.name; version = $Version; 'bom-ref' = $AppRef } }
        components = @($Components); dependencies = @($Graph)
    } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $Payload 'sbom.cdx.json') -Encoding utf8
    foreach ($Name in 'stream-path.exe', 'spc.exe') {
        $ActualVersion = & (Join-Path $Payload $Name) --version
        if ($LASTEXITCODE -ne 0 -or $ActualVersion -ne "stream-path $Version") {
            throw "The packaged CLI failed the version check: $Name"
        }
    }
    $Zip = Join-Path $OutputDirectory "StreamPath.CLI.$Version.windows-x64.zip"
    # 将许可文件的暂存副本限制在 ZIP 日期范围内。
    Get-ChildItem -LiteralPath $Payload -Recurse -File | ForEach-Object {
        if ($_.LastWriteTime.Year -lt 1980 -or $_.LastWriteTime.Year -gt 2107) {
            $_.LastWriteTime = [datetime]::new(1980, 1, 1)
        }
    }
    Compress-Archive -Path (Join-Path $Payload '*') -DestinationPath $Zip
    $Hash = (Get-FileHash -LiteralPath $Zip -Algorithm SHA256).Hash.ToLowerInvariant()
    "$Hash  $([IO.Path]::GetFileName($Zip))" | Set-Content -LiteralPath "$Zip.sha256" -Encoding ascii
    Write-Host "CLI package: $Zip"
} finally {
    if ($ZipOnly) {
        Remove-Item -LiteralPath $Payload -Recurse -Force
    }
}
if ($PassThru) { $Zip }
