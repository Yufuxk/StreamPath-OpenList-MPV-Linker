function Add-StreamPathMcpPayload {
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$Payload,
        [Parameter(Mandatory)][string]$CliVersion,
        [string]$CargoTargetDirectory,
        [switch]$SkipAnalyze
    )

    $Target = 'x86_64-pc-windows-msvc'
    $PreviousVersion = $env:STREAMPATH_CLI_VERSION
    $PreviousTarget = $env:CARGO_TARGET_DIR
    Push-Location (Join-Path $ProjectRoot 'mcp')
    try {
        $env:STREAMPATH_CLI_VERSION = $CliVersion
        if ($CargoTargetDirectory) { $env:CARGO_TARGET_DIR = $CargoTargetDirectory }
        if (-not $SkipAnalyze) {
            cargo clippy --locked --release --target $Target --all-targets -- -D warnings | Out-Host
            if ($LASTEXITCODE -ne 0) { throw 'MCP static analysis failed.' }
        }
        cargo build --locked --release --target $Target --bin streampath-mcp | Out-Host
        if ($LASTEXITCODE -ne 0) { throw 'The MCP Release build failed.' }
        $MetadataJson = cargo metadata --locked --format-version 1 --filter-platform $Target
        if ($LASTEXITCODE -ne 0) { throw 'Could not read the locked MCP dependencies.' }
        $Metadata = $MetadataJson | ConvertFrom-Json
    } finally {
        $env:STREAMPATH_CLI_VERSION = $PreviousVersion
        $env:CARGO_TARGET_DIR = $PreviousTarget
        Pop-Location
    }

    $Package = $Metadata.packages | Where-Object { $_.id -eq $Metadata.resolve.root }
    $Binary = Join-Path $Payload 'streampath-mcp.exe'
    Copy-Item -LiteralPath (Join-Path $Metadata.target_directory "$Target/release/streampath-mcp.exe") -Destination $Binary
    $VersionLine = & $Binary --version
    if ($LASTEXITCODE -ne 0 -or $VersionLine -ne "streampath-mcp $($Package.version)") {
        throw 'The packaged MCP server failed its version check.'
    }

    $Mcp = Join-Path $Payload 'mcp'
    $Licenses = Join-Path $Mcp 'licenses'
    $null = New-Item -ItemType Directory -Path $Licenses -Force
    Copy-Item -LiteralPath (Join-Path $ProjectRoot 'docs/mcp-local/USER.md') -Destination (Join-Path $Mcp 'README.md')
    Copy-Item -LiteralPath (Join-Path $ProjectRoot 'docs/mcp-local/client-example.toml') -Destination $Mcp
    $Refs = @{}
    $Resolved = @{}
    foreach ($Node in $Metadata.resolve.nodes) { $Resolved[$Node.id] = $true }
    $McpRef = "pkg:cargo/streampath-mcp@$($Package.version)"
    $CliRef = "pkg:cargo/streampath-cli@$CliVersion"
    $Refs[$Package.id] = $McpRef
    $Dependencies = foreach ($Dependency in ($Metadata.packages | Sort-Object name, version)) {
        if ($Dependency.id -eq $Package.id -or -not $Resolved.ContainsKey($Dependency.id)) { continue }
        $Ref = "pkg:cargo/$($Dependency.name)@$($Dependency.version)"
        $Refs[$Dependency.id] = $Ref
        $Source = Split-Path $Dependency.manifest_path -Parent
        $Files = @(Get-ChildItem -LiteralPath $Source -File | Where-Object { $_.Name -match '^(LICEN[CS]E|COPYING|NOTICE|UNLICENSE)([._-]|$)' })
        if ($Dependency.license_file) { $Files += Get-Item -LiteralPath (Join-Path $Source $Dependency.license_file) }
        $Files = @($Files | Sort-Object FullName -Unique)
        $Folder = "$($Dependency.name)-$($Dependency.version)"
        if ($Files.Count -gt 0) {
            $Destination = New-Item -ItemType Directory -Path (Join-Path $Licenses $Folder)
            $Files | Copy-Item -Destination $Destination.FullName
        }
        [ordered]@{ name=$Dependency.name; version=$Dependency.version; purl=$Ref; license=$Dependency.license;
            licenseFiles=@($Files | ForEach-Object { "licenses/$Folder/$($_.Name)" }) }
    }
    $Graph = foreach ($Node in $Metadata.resolve.nodes) {
        $Edges = @($Node.dependencies | Where-Object { $Refs.ContainsKey($_) } | ForEach-Object { $Refs[$_] } | Sort-Object -Unique)
        if ($Node.id -eq $Package.id) { $Edges += $CliRef }
        @{ ref=$Refs[$Node.id]; dependsOn=$Edges }
    }
    $Components = @(foreach ($Dependency in $Dependencies) {
        $Component = @{ type='library'; name=$Dependency.name; version=$Dependency.version; 'bom-ref'=$Dependency.purl; purl=$Dependency.purl }
        if ($Dependency.license) { $Component.licenses = @(@{expression=$Dependency.license}) }
        $Component
    })
    $Components += @{ type='application'; name='streampath-cli'; version=$CliVersion; 'bom-ref'=$CliRef; purl=$CliRef }
    @{ bomFormat='CycloneDX'; specVersion='1.5'; version=1; metadata=@{component=@{type='application'; name='streampath-mcp'; version=$Package.version; 'bom-ref'=$McpRef}};
       components=$Components; dependencies=@($Graph) } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $Mcp 'sbom.cdx.json') -Encoding utf8
    ConvertTo-Json -InputObject @($Dependencies) -Depth 5 | Set-Content -LiteralPath (Join-Path $Mcp 'dependencies.json') -Encoding utf8
    @{ version=$Package.version; pairedCliVersion=$CliVersion; cliApiVersion='1'; transport='stdio'; architecture='windows-x64' } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Mcp 'release.json') -Encoding utf8
    return $Package.version
}
