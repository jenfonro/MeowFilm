$ErrorActionPreference = 'Stop'

# Developer workspace paths only; never an application's data-directory policy.
function Assert-WindowsPath {
    param([Parameter(Mandatory)][string]$Owner, [Parameter(Mandatory)][string]$Path, [switch]$AllowRoot)
    foreach ($Value in @($Owner, $Path)) {
        if ($Value -notmatch '^[A-Za-z]:[\\/][^:]*$') {
            throw 'Windows development paths must be absolute local paths, without alternate data streams.'
        }
    }
    $Base = [IO.Path]::GetFullPath($Owner).TrimEnd([char[]]"\/")
    $Full = [IO.Path]::GetFullPath($Path).TrimEnd([char[]]"\/")
    if (-not (($AllowRoot -and $Full.Equals($Base, [StringComparison]::OrdinalIgnoreCase)) -or
        $Full.StartsWith($Base + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase))) {
        throw "Development path leaves its Windows owner: $Full"
    }
    return $Full
}

function New-WindowsDirectory {
    param([Parameter(Mandatory)][string]$Path, [string]$Owner = $WindowsTmpRoot)
    $Full = Assert-WindowsPath -Owner $Owner -Path $Path
    [IO.Directory]::CreateDirectory($Full) | Out-Null
    return $Full
}

$WindowsRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$WindowsAppRoot = Join-Path $WindowsRoot 'apps\windows'
$WindowsBuildRoot = Join-Path $WindowsRoot 'build\windows'
$WindowsTmpRoot = Join-Path $WindowsRoot 'tmp'
$WindowsNuGetConfig = Join-Path $WindowsAppRoot 'NuGet.Config'
$null = Assert-WindowsPath -Owner $WindowsRoot -Path $WindowsRoot -AllowRoot
$null = Assert-WindowsPath -Owner $WindowsRoot -Path $WindowsBuildRoot
$null = Assert-WindowsPath -Owner $WindowsRoot -Path $WindowsTmpRoot
$WindowsDeveloperRoot = if (Test-Path Env:MEOWFILM_DEVELOPER_ROOT) { $env:MEOWFILM_DEVELOPER_ROOT } else { 'E:\Developer' }
$WindowsCacheRoot = Join-Path $WindowsDeveloperRoot 'cache'
$WindowsToolsRoot = Join-Path $WindowsDeveloperRoot 'tools'

# Resolve tools from PATH; native preparation and packaging verify their locked inputs.
function Resolve-WindowsTool([string]$Name) {
    $Command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $Command) { throw "Windows development requires $Name on PATH." }
    return $Command.Source
}
$WindowsDotnet = Resolve-WindowsTool 'dotnet.exe'
$WindowsNodeVersion = (Get-Content -LiteralPath (Join-Path $WindowsRoot 'scripts\script-host-native.json') -Raw | ConvertFrom-Json).build.node
$WindowsNodeRuntime = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'node-runtime.json') -Raw | ConvertFrom-Json
$WindowsToolNode = Join-Path $WindowsToolsRoot "node-v$WindowsNodeVersion-win-x64\node.exe"
$WindowsNode = if (Test-Path Env:MEOWFILM_BUILD_NODE) { $env:MEOWFILM_BUILD_NODE }
    elseif (Test-Path -LiteralPath $WindowsToolNode -PathType Leaf) { $WindowsToolNode }
    else { Resolve-WindowsTool 'node.exe' }
if (-not (Test-Path -LiteralPath $WindowsNode -PathType Leaf) -or
    (Get-FileHash -LiteralPath $WindowsNode -Algorithm SHA256).Hash.ToLowerInvariant() -ne $WindowsNodeRuntime.sha256) {
    throw "Windows build requires the locked official win-x64 Node $WindowsNodeVersion. Set MEOWFILM_BUILD_NODE to its node.exe."
}
$WindowsNpmCli = Join-Path (Split-Path $WindowsNode) 'node_modules\npm\bin\npm-cli.js'
$WindowsPython = Resolve-WindowsTool 'python.exe'
$WindowsGit = Resolve-WindowsTool 'git.exe'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$OutputEncoding = [Text.UTF8Encoding]::new($false)
$env:MSBUILDDISABLENODEREUSE = '1'
$env:UseSharedCompilation = 'false'

function Enter-WindowsLock([string]$Path) {
    if (-not ('MeowFilmBuild.FileLock' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace MeowFilmBuild {
    public static class FileLock {
        [StructLayout(LayoutKind.Sequential)]
        private struct Overlapped {
            public UIntPtr Internal;
            public UIntPtr InternalHigh;
            public uint Offset;
            public uint OffsetHigh;
            public IntPtr Event;
        }
        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool LockFileEx(SafeFileHandle file, uint flags,
            uint reserved, uint lengthLow, uint lengthHigh, ref Overlapped overlapped);
        public static FileStream Enter(string path) {
            var stream = File.Open(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.ReadWrite);
            var overlapped = new Overlapped();
            if (!LockFileEx(stream.SafeFileHandle, 2, 0, 1, 0, ref overlapped)) {
                int error = Marshal.GetLastWin32Error();
                stream.Dispose();
                throw new Win32Exception(error);
            }
            return stream;
        }
    }
}
'@
    }
    return [MeowFilmBuild.FileLock]::Enter($Path)
}

function Invoke-WindowsTool {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @()
    )
    $SavedPreference = $ErrorActionPreference
    try {
        # Windows PowerShell 5 turns redirected native stderr into error records;
        # honor the child process's real exit code instead of aborting on warnings.
        $ErrorActionPreference = 'Continue'
        & $Executable @Arguments
        $ExitCode = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $SavedPreference }
    if ($ExitCode -ne 0) { exit $ExitCode }
}

function Invoke-WindowsLoggedTool {
    param(
        [Parameter(Mandatory)][string]$Executable,
        [string[]]$Arguments = @(),
        [Parameter(Mandatory)][string]$Log,
        [string]$WorkingDirectory = $WindowsRoot
    )
    $null = Assert-WindowsPath -Owner $WindowsTmpRoot -Path $Log
    $null = Assert-WindowsPath -Owner $WindowsRoot -Path $WorkingDirectory -AllowRoot
    if (-not (Test-Path -LiteralPath $Executable -PathType Leaf)) { throw 'Logged executable is missing.' }
    $SavedPreference = $ErrorActionPreference
    Push-Location $WorkingDirectory
    try {
        # Windows PowerShell 5 turns redirected native stderr into error records.
        # A diagnostic must not terminate a test group before it can summarize.
        $ErrorActionPreference = 'Continue'
        & $Executable @Arguments 2>&1 | Tee-Object -FilePath $Log -ErrorAction Stop | Out-Host
        $ExitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $SavedPreference
        Pop-Location
    }
    return [int]$ExitCode
}
