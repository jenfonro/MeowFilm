# Prepares locked dependencies and the common native runtime with its default caches.
. (Join-Path $PSScriptRoot 'environment.ps1')
Push-Location $WindowsRoot
try {
    & $WindowsNode (Join-Path $WindowsRoot 'scripts\shared\verify-dependency-lock.mjs')
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    $LockHash = (Get-FileHash -LiteralPath (Join-Path $WindowsRoot 'package-lock.json') -Algorithm SHA256).Hash.ToLowerInvariant()
    $InstalledLock = Join-Path $WindowsRoot 'node_modules\.meowfilm-lock.sha256'
    if (-not (Test-Path -LiteralPath $InstalledLock) -or [IO.File]::ReadAllText($InstalledLock).Trim() -cne $LockHash) {
        & $WindowsNode $WindowsNpmCli ci --ignore-scripts --no-audit --no-fund
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        [IO.File]::WriteAllText($InstalledLock, $LockHash + "`n", [Text.UTF8Encoding]::new($false))
    }
    $SavedPreference = $ErrorActionPreference
    try {
        # Windows PowerShell 5 converts node-gyp's native stderr diagnostics into
        # error records; keep draining the child process and use its real exit code.
        $ErrorActionPreference = 'Continue'
        & $WindowsNode (Join-Path $PSScriptRoot 'ensure-runtime-native.mjs')
        $NativeExit = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $SavedPreference }
    if ($NativeExit -ne 0) { exit $NativeExit }
}
finally { Pop-Location }
