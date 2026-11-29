param(
    [ValidateSet('Release', 'Debug')][string]$Configuration = 'Release',
    [ValidateRange(1, 128)][int]$Jobs = [Math]::Max(1, [Environment]::ProcessorCount),
    [string]$PkgConfig = '',
    [switch]$BaseDependenciesOnly
)
. (Join-Path $PSScriptRoot 'environment.ps1')
$support = Join-Path $PSScriptRoot 'build-film-kernel-support.py'
$driver = Join-Path $PSScriptRoot 'build-film-kernel-driver.mjs'
$lock = Join-Path $WindowsRoot '.cache/windows-film-kernel/build.lock'
$mode = if ($BaseDependenciesOnly) { '--base-only' } else { '--full' }
& $WindowsPython -B $support lock-run $lock $WindowsNode $driver $WindowsPython $Configuration $Jobs $PkgConfig $mode
if ($LASTEXITCODE -ne 0) { throw "Film kernel build failed ($LASTEXITCODE)" }
