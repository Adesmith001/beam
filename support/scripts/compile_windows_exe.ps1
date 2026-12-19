param(
    [switch]$Unsigned,
    [string]$SignToolCommand
)

$ErrorActionPreference = 'Stop'
if (-not $Unsigned -and [string]::IsNullOrWhiteSpace($SignToolCommand)) {
    throw 'Provide -SignToolCommand for a signed installer, or use -Unsigned for a test build.'
}
if ($Unsigned -and -not [string]::IsNullOrWhiteSpace($SignToolCommand)) {
    throw 'Use either -Unsigned or -SignToolCommand, not both.'
}
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$appDir = Join-Path $repoRoot 'app'
$staging = Join-Path ([System.IO.Path]::GetTempPath()) ("beam-installer-" + [guid]::NewGuid().ToString('N'))
$payload = Join-Path $staging 'payload'
$result = Join-Path $staging 'result'
$releaseDir = Join-Path $repoRoot 'build/releases'

try {
    New-Item -ItemType Directory -Path $payload, $result -Force | Out-Null
    Push-Location $appDir
    try {
        & fvm flutter pub get
        if ($LASTEXITCODE -ne 0) { throw 'Flutter dependency resolution failed' }
        & fvm flutter build windows --release
        if ($LASTEXITCODE -ne 0) { throw 'Windows build failed' }
    } finally {
        Pop-Location
    }

    Copy-Item -Path (Join-Path $appDir 'build/windows/x64/runner/Release/*') -Destination $payload -Recurse
    Copy-Item -LiteralPath (Join-Path $appDir 'assets/packaging/logo.ico') -Destination $payload
    Copy-Item -Path (Join-Path $repoRoot 'support/build/windows/x64/*') -Destination $payload -Recurse
    $arguments = @("/DPayloadDir=$payload", "/DResultDir=$result")
    if ($Unsigned) {
        $arguments += '/DSkipSignTool'
    } else {
        $arguments += "/SMySignTool=$SignToolCommand"
    }
    $arguments += (Join-Path $repoRoot 'support/scripts/compile_windows_exe-inno.iss')
    & iscc @arguments
    if ($LASTEXITCODE -ne 0) { throw 'Inno Setup compilation failed' }

    New-Item -ItemType Directory -Path $releaseDir -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $result 'beam.exe') -Destination (Join-Path $releaseDir 'beam.exe')
    Write-Output "Created $(Join-Path $releaseDir 'beam.exe')"
} finally {
    if (Test-Path -LiteralPath $staging) {
        $resolvedStaging = (Resolve-Path -LiteralPath $staging).Path
        $tempRoot = (Resolve-Path -LiteralPath ([System.IO.Path]::GetTempPath())).Path.TrimEnd('\') + '\'
        if (-not $resolvedStaging.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to remove staging outside the temporary directory: $resolvedStaging"
        }
        Remove-Item -LiteralPath $resolvedStaging -Recurse -Force
    }
}
