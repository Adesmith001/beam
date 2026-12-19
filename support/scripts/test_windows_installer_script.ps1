$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$fixture = Join-Path ([System.IO.Path]::GetTempPath()) ("beam-installer-test-" + [guid]::NewGuid().ToString('N'))
try {
    $scriptDir = Join-Path $fixture 'support/scripts'
    $appDir = Join-Path $fixture 'app'
    $windowsDir = Join-Path $fixture 'support/build/windows/x64'
    New-Item -ItemType Directory -Path $scriptDir, $windowsDir, (Join-Path $appDir 'assets/packaging') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'compile_windows_exe.ps1') -Destination $scriptDir
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'compile_windows_exe-inno.iss') -Destination $scriptDir
    Copy-Item -LiteralPath (Join-Path $repoRoot 'app/assets/packaging/logo.ico') -Destination (Join-Path $appDir 'assets/packaging')
    Set-Content -LiteralPath (Join-Path $windowsDir 'runtime.dll') -Value 'runtime'

    function fvm {
        if (($args -join ' ') -eq 'flutter build windows --release') {
            $bundle = Join-Path (Get-Location).Path 'build/windows/x64/runner/Release'
            New-Item -ItemType Directory -Path $bundle -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $bundle 'localsend_app.exe') -Value 'executable'
        }
        $global:LASTEXITCODE = 0
    }
    function iscc {
        $payloadArg = $args | Where-Object { $_ -like '/DPayloadDir=*' }
        $resultArg = $args | Where-Object { $_ -like '/DResultDir=*' }
        $payload = $payloadArg.Substring('/DPayloadDir='.Length)
        $result = $resultArg.Substring('/DResultDir='.Length)
        foreach ($name in @('localsend_app.exe', 'runtime.dll', 'logo.ico')) {
            if (-not (Test-Path -LiteralPath (Join-Path $payload $name))) { throw "Missing staged $name" }
        }
        if ($global:beamTestExpectUnsigned -and $args -notcontains '/DSkipSignTool') { throw 'Unsigned build did not disable signing' }
        if (-not $global:beamTestExpectUnsigned -and $args -notcontains '/SMySignTool=fake-signer $f') { throw 'Signing command was not passed to Inno Setup' }
        Set-Content -LiteralPath (Join-Path $result 'beam.exe') -Value 'installer'
        $global:LASTEXITCODE = 0
    }
    $global:beamTestExpectUnsigned = $true
    & (Join-Path $scriptDir 'compile_windows_exe.ps1') -Unsigned
    if (-not (Test-Path -LiteralPath (Join-Path $fixture 'build/releases/beam.exe'))) { throw 'Installer was not copied to releases' }
    $global:beamTestExpectUnsigned = $false
    & (Join-Path $scriptDir 'compile_windows_exe.ps1') -SignToolCommand 'fake-signer $f'
    Write-Output 'Windows installer staging smoke test passed'
} finally {
    Remove-Variable -Name beamTestExpectUnsigned -Scope Global -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $fixture) {
        $resolved = (Resolve-Path -LiteralPath $fixture).Path
        $tempRoot = (Resolve-Path -LiteralPath ([System.IO.Path]::GetTempPath())).Path.TrimEnd('\') + '\'
        if (-not $resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) { throw "Unexpected fixture path: $resolved" }
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
