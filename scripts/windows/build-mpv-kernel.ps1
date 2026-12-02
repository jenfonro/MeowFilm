param(
    [ValidateSet('Release', 'Debug')][string]$Configuration = 'Release',
    [ValidateRange(1, 128)][int]$Jobs = [Math]::Max(1, [Environment]::ProcessorCount),
    [string]$PkgConfig = ''
)
. (Join-Path $PSScriptRoot 'environment.ps1')
$support = Join-Path $PSScriptRoot 'build-mpv-kernel-support.py'
$driver = Join-Path $PSScriptRoot 'build-mpv-kernel-driver.mjs'
$lock = Join-Path $WindowsRoot '.cache/windows-mpv-kernel/build.lock'
Invoke-WindowsTool $WindowsPython @('-B', $support, 'lock-run', $lock, $WindowsNode, $driver,
    $WindowsPython, $Configuration, $Jobs, $PkgConfig)
