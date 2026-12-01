# Prepares locked dependencies and the common native runtime with its default caches.
. (Join-Path $PSScriptRoot 'environment.ps1')
Push-Location $WindowsRoot
try {
    Invoke-WindowsTool $WindowsNode @((Join-Path $WindowsRoot 'scripts\shared\verify-dependency-lock.mjs'))
    $LockHash = (Get-FileHash -LiteralPath (Join-Path $WindowsRoot 'package-lock.json') -Algorithm SHA256).Hash.ToLowerInvariant()
    $InstalledLock = Join-Path $WindowsRoot 'node_modules\.meowfilm-lock.sha256'
    if (-not (Test-Path -LiteralPath $InstalledLock) -or [IO.File]::ReadAllText($InstalledLock).Trim() -cne $LockHash) {
        Invoke-WindowsTool $WindowsNode @($WindowsNpmCli, 'ci', '--ignore-scripts', '--no-audit', '--no-fund')
        [IO.File]::WriteAllText($InstalledLock, $LockHash + "`n", [Text.UTF8Encoding]::new($false))
    }
    Invoke-WindowsTool $WindowsNode @((Join-Path $PSScriptRoot 'ensure-runtime-native.mjs'))
}
finally { Pop-Location }
