param(
    [ValidateSet('Debug','Release')][string]$Configuration = 'Release',
    [ValidateRange(1,256)][int]$Jobs = [Environment]::ProcessorCount
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'environment.ps1')

function Run([string]$Executable, [string[]]$Arguments) {
    $Saved = $ErrorActionPreference
    try { $ErrorActionPreference = 'Continue'; & $Executable @Arguments; $Code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $Saved }
    if ($Code -ne 0) { Write-Output "audio_kernel_tool_exit=$Code"; exit $Code }
}
function Text([string]$Executable, [string[]]$Arguments) {
    $Result = & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Audio-kernel tool failed: $Executable" }
    return (($Result -join "`n").Trim())
}
function Hash([string]$Path) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Save([string]$Path, [string]$Value) {
    if (-not (Test-Path -LiteralPath $Path) -or [IO.File]::ReadAllText($Path) -cne $Value) {
        [IO.File]::WriteAllText($Path, $Value, [Text.UTF8Encoding]::new($false))
    }
}
function AtomicCopy([string]$Source, [string]$Destination) {
    $temp = "$Destination.stage-$PID"
    Copy-Item -LiteralPath $Source -Destination $temp -Force
    if (Test-Path -LiteralPath $Destination) { [IO.File]::Replace($temp, $Destination, [NullString]::Value) }
    else { [IO.File]::Move($temp, $Destination) }
}
function AtomicSave([string]$Path, [string]$Value) {
    $temp = "$Path.stage-$PID"
    [IO.File]::WriteAllText($temp, $Value, [Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
    else { [IO.File]::Move($temp, $Path) }
}
function Prepare {
    $Saved = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $Result = & $WindowsNode (Join-Path $PSScriptRoot 'prepare-audio-kernel.mjs')
        $Code = $LASTEXITCODE
        if ($Code -ne 0) { exit $Code }
        return ($Result | ConvertFrom-Json)
    } finally { $ErrorActionPreference = $Saved }
}

$Gcc = Resolve-WindowsTool 'gcc.exe'; $Nasm = Resolve-WindowsTool 'nasm.exe'; $Objdump = Resolve-WindowsTool 'objdump.exe'
$Git = $WindowsGit
$Make = Get-Command gmake.exe,mingw32-make.exe -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $Make) { throw 'Audio FFmpeg requires the installed MinGW GNU make.' }
$Bash = Join-Path (Split-Path (Split-Path $Git)) 'bin\bash.exe'
if (-not (Test-Path -LiteralPath $Bash)) { throw 'Audio FFmpeg requires the installed Git Bash.' }
$Prepared = Prepare
$Lock = $Prepared.lock; $Cache = $Prepared.cache
$null = Assert-WindowsPath -Owner $WindowsRoot -Path $Cache
$null = Assert-WindowsPath -Owner $WindowsCacheRoot -Path $Prepared.shared
$Triple = Text $Gcc @('-dumpmachine'); $Version = Text $Gcc @('-dumpfullversion')
if ($Triple -cne $Lock.toolchain.target -or $Version -cne $Lock.toolchain.gccVersion) {
    throw 'Audio FFmpeg requires the locked GCC 13.2.0 x86_64-w64-mingw32 toolchain.'
}
$RuntimeHeader = [IO.Path]::GetFullPath((Join-Path (Split-Path $Gcc) '..\x86_64-w64-mingw32\include\_mingw_mac.h'))
$RuntimeText = [IO.File]::ReadAllText($RuntimeHeader)
$RuntimeVersion = (@('MAJOR','MINOR','BUGFIX') | ForEach-Object {
    if ($RuntimeText -notmatch "(?m)^#define __MINGW64_VERSION_$_\s+(\d+)\s*$") { throw 'Missing MinGW runtime version.' }
    $Matches[1]
}) -join '.'
if ($RuntimeVersion -cne $Lock.toolchain.mingwRuntimeVersion) { throw 'Audio FFmpeg MinGW runtime version mismatch.' }

$FfmpegLockSubset = [ordered]@{
    schema = $Lock.schema; architecture = $Lock.architecture; binding = $Lock.binding
    source = $Lock.source; toolchain = $Lock.toolchain; libraries = $Lock.libraries
    configure = $Lock.configure
}
$FfmpegInputs = [ordered]@{
    schema = 1; architecture = $Lock.architecture; lock = $FfmpegLockSubset; prepared = $Prepared.prepared
    downloadRecipe = $Prepared.downloadRecipe; target = $Triple; gccVersion = $Version
    nativeConfiguration = 'Release'; tools = [ordered]@{}; runtimeLibraries = [ordered]@{}; recipes = [ordered]@{}
}
foreach ($Pair in @(@('gcc',$Gcc),@('nasm',$Nasm),@('objdump',$Objdump),@('make',$Make.Source),@('bash',$Bash))) {
    $FfmpegInputs.tools[$Pair[0]] = [ordered]@{ path = $Pair[1]; sha256 = Hash $Pair[1] }
}
foreach ($Name in @('cc1','collect2','ld','as')) {
    $Path = [IO.Path]::GetFullPath((Text $Gcc @("-print-prog-name=$Name")))
    $FfmpegInputs.tools[$Name] = [ordered]@{ path = $Path; sha256 = Hash $Path }
}
foreach ($Name in @('libgcc.a','libgcc_eh.a','libmingw32.a','libmingwex.a','libmoldname.a','libucrt.a',
    'libwinpthread.a','libkernel32.a','libadvapi32.a','libbcrypt.a','libole32.a','libuser32.a','libpsapi.a','libshell32.a','libshlwapi.a')) {
    $Path = [IO.Path]::GetFullPath((Text $Gcc @("-print-file-name=$Name")))
    $FfmpegInputs.runtimeLibraries[$Name] = [ordered]@{ path = $Path; sha256 = Hash $Path }
}
$FfmpegInputs.runtimeHeader = Hash $RuntimeHeader
foreach ($Name in @('prepare-audio-kernel.mjs','build-audio-kernel.ps1','build-audio-kernel-ffmpeg.sh')) {
    $FfmpegInputs.recipes[$Name] = Hash (Join-Path $PSScriptRoot $Name)
}

$AudioSourceDir = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\apps\windows\native\AudioKernel'))
$WasapiHeader = Join-Path $AudioSourceDir 'meowfilm_audio_wasapi.h'
$WasapiSource = Join-Path $AudioSourceDir 'meowfilm_audio_wasapi.c'
$WasapiInputs = [ordered]@{
    schema = 1; architecture = $Lock.architecture; wasapi = $Lock.wasapi
    target = $Triple; gccVersion = $Version; runtimeVersion = $RuntimeVersion
    header = Hash $WasapiHeader; source = Hash $WasapiSource
    tools = [ordered]@{ gcc = $FfmpegInputs.tools['gcc']; cc1 = $FfmpegInputs.tools['cc1']; collect2 = $FfmpegInputs.tools['collect2']; ld = $FfmpegInputs.tools['ld']; as = $FfmpegInputs.tools['as'] }
    runtimeLibraries = [ordered]@{}
    recipe = Hash (Join-Path $PSScriptRoot 'build-audio-kernel.ps1')
}
foreach ($Name in @('libgcc.a','libmingw32.a','libmingwex.a','libmoldname.a','libucrt.a','libole32.a','libavrt.a','libkernel32.a','libuser32.a')) {
    $Path = [IO.Path]::GetFullPath((Text $Gcc @("-print-file-name=$Name")))
    $WasapiInputs.runtimeLibraries[$Name] = [ordered]@{ path = $Path; sha256 = Hash $Path }
}

[IO.Directory]::CreateDirectory($Cache) | Out-Null
$InputPath = Join-Path $Cache 'inputs.json'
Save $InputPath (($FfmpegInputs | ConvertTo-Json -Depth 16 -Compress) + "`n")
$FfmpegIdentity = Hash $InputPath

$WasapiInputPath = Join-Path $Cache 'wasapi-inputs.json'
Save $WasapiInputPath (($WasapiInputs | ConvertTo-Json -Depth 16 -Compress) + "`n")
$WasapiIdentity = Hash $WasapiInputPath

$Shared = Join-Path $Prepared.shared $FfmpegIdentity
[IO.Directory]::CreateDirectory($Prepared.shared) | Out-Null
Get-ChildItem -LiteralPath $Prepared.shared -Directory -Filter '*.stage-*' -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force
$LockPath = $Shared + '.lock'
$Claim = Enter-WindowsLock $LockPath
$StageCreated = $false

try {
    $FfmpegDlls = @($Lock.libraries | ForEach-Object { "$($_.name)-$($_.major).dll" })
    $WasapiDll = $Lock.wasapi.file
    $AllDlls = @($FfmpegDlls) + @($WasapiDll)

    $Stage = $Shared + ".stage-$PID"
    if (-not (Test-Path -LiteralPath $Shared)) {
        $Build = Join-Path $Cache "build\$FfmpegIdentity"
        $Prefix = Join-Path $Cache "install\$FfmpegIdentity"
        [IO.Directory]::CreateDirectory($Build) | Out-Null
        $Flags = Join-Path $Build 'configure-flags.txt'
        Save $Flags (($Lock.configure -join "`n") + "`n")
        Run $Bash @((Join-Path $PSScriptRoot 'build-audio-kernel-ffmpeg.sh'),$Prepared.source,$Build,$Prefix,
            $Gcc,$Make.Source,$Nasm,$Flags,$FfmpegIdentity,"$Jobs")
        if (Test-Path -LiteralPath $Stage) { throw 'Audio artifact staging directory is already occupied.' }
        [IO.Directory]::CreateDirectory($Stage) | Out-Null
        $StageCreated = $true
        foreach ($Dll in $FfmpegDlls) { Copy-Item -LiteralPath (Join-Path $Prefix "bin\$Dll") -Destination $Stage }
        $Artifact = $Stage
    } else { $Artifact = $Shared }
    $null = Assert-WindowsPath -Owner $Prepared.shared -Path $Artifact
    $PresentFfmpegDlls = @(Get-ChildItem -LiteralPath $Artifact -File -Filter '*.dll' | Where-Object { $_.Name -cne $WasapiDll }).Name | Sort-Object
    if (($PresentFfmpegDlls -join ',') -cne (($FfmpegDlls | Sort-Object) -join ',')) { throw 'Audio artifact DLL inventory mismatch.' }

    $WasapiCacheDir = Join-Path $Cache "wasapi\$WasapiIdentity"
    $WasapiClaim = Enter-WindowsLock ($WasapiCacheDir + '.lock')
    $Output = Join-Path $Cache 'output'
    [IO.Directory]::CreateDirectory($Output) | Out-Null
    $OutputClaim = Enter-WindowsLock (Join-Path $Output '.lock')
    $WasapiCacheDll = Join-Path $WasapiCacheDir $WasapiDll
    if (-not (Test-Path -LiteralPath $WasapiCacheDll)) {
        $WasapiStageDir = $WasapiCacheDir + ".stage-$PID"
        if (Test-Path -LiteralPath $WasapiStageDir) { Remove-Item -LiteralPath $WasapiStageDir -Recurse -Force }
        [IO.Directory]::CreateDirectory($WasapiStageDir) | Out-Null
        try {
            $WasapiOut = Join-Path $WasapiStageDir $WasapiDll
            Run $Gcc @(
                '-shared','-O2','-std=c11','-Wall','-Wextra','-Werror',
                '-DUNICODE','-D_UNICODE','-DWIN32_LEAN_AND_MEAN','-DCOBJMACROS',
                "-DMEOW_AUDIO_WASAPI_BUILD_IDENTITY=`"$WasapiIdentity`"",
                '-fno-ident','-Wl,--no-insert-timestamp','-Wl,--gc-sections','-static-libgcc',
                '-o',$WasapiOut,$WasapiSource,
                '-lole32','-lavrt','-lkernel32','-luser32'
            )
            [IO.Directory]::CreateDirectory((Split-Path -Parent $WasapiCacheDir)) | Out-Null
            if (Test-Path -LiteralPath $WasapiCacheDir) { Remove-Item -LiteralPath $WasapiCacheDir -Recurse -Force }
            [IO.Directory]::Move($WasapiStageDir, $WasapiCacheDir)
        } finally {
            if (Test-Path -LiteralPath $WasapiStageDir) { Remove-Item -LiteralPath $WasapiStageDir -Recurse -Force }
        }
    }

    if (-not ('MeowAudioNativeAudit' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class MeowAudioNativeAudit {
    [DllImport("kernel32", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr LoadLibraryEx(string path, IntPtr file, uint flags);
    [DllImport("kernel32", CharSet = CharSet.Ansi)]
    private static extern IntPtr GetProcAddress(IntPtr module, string name);
    [DllImport("kernel32")]
    public static extern bool FreeLibrary(IntPtr module);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate uint VersionFunction();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate IntPtr TextFunction();
    public static IntPtr Export(IntPtr module, string name) {
        var result = GetProcAddress(module, name);
        if (result == IntPtr.Zero) throw new EntryPointNotFoundException(name);
        return result;
    }
    public static uint Version(IntPtr module, string name) {
        return ((VersionFunction)Marshal.GetDelegateForFunctionPointer(Export(module, name), typeof(VersionFunction)))();
    }
    public static string Text(IntPtr module, string name) {
        return Marshal.PtrToStringAnsi(((TextFunction)Marshal.GetDelegateForFunctionPointer(Export(module, name), typeof(TextFunction)))());
    }
}
'@
    }

    $Files = [ordered]@{}; $Handles = [Collections.Generic.List[IntPtr]]::new()
    $NativeConfiguration = $null
    try {
        foreach ($Library in $Lock.libraries) {
            $Dll = "$($Library.name)-$($Library.major).dll"; $Path = Join-Path $Artifact $Dll
            $null = Assert-WindowsPath -Owner $Artifact -Path $Path
            $Pe = Text $Objdump @('-p',$Path)
            if ($Pe -notmatch 'file format pei-x86-64') { throw "Audio DLL is not Windows x64: $Dll" }
            $Imports = @([regex]::Matches($Pe, 'DLL Name:\s+([^\r\n]+)') |
                ForEach-Object { $_.Groups[1].Value.Trim().ToLowerInvariant() } | Sort-Object -Unique)
            foreach ($Import in $Imports) {
                if ($Import -notin $AllDlls -and $Import -notin $Lock.systemImports -and
                    $Import -notmatch '^api-ms-win-crt-[a-z0-9-]+\.dll$') { throw "Unshipped audio DLL dependency: $Import" }
            }
            $Handle = [MeowAudioNativeAudit]::LoadLibraryEx($Path, [IntPtr]::Zero, 0x900)
            if ($Handle -eq [IntPtr]::Zero) { throw "Unable to load verified audio DLL: $Dll" }
            $Handles.Add($Handle)
            $ExpectedVersion = ($Library.major -shl 16) -bor ($Library.minor -shl 8) -bor $Library.micro
            if ([MeowAudioNativeAudit]::Version($Handle, "$($Library.name)_version") -ne $ExpectedVersion -or
                [MeowAudioNativeAudit]::Text($Handle, "$($Library.name)_license") -cne $Lock.toolchain.license) {
                throw "Audio DLL ABI or LGPL license mismatch: $Dll"
            }
            $LibraryConfiguration = [MeowAudioNativeAudit]::Text($Handle, "$($Library.name)_configuration")
            if ($null -eq $NativeConfiguration) {
                $NativeConfiguration = $LibraryConfiguration
                if ([MeowAudioNativeAudit]::Text($Handle, 'av_version_info') -cne $Lock.source.version) {
                    throw 'Audio DLL FFmpeg release mismatch.'
                }
            } elseif ($LibraryConfiguration -cne $NativeConfiguration) { throw 'Mixed audio DLL build configurations.' }
            $Files[$Dll] = [ordered]@{ sha256 = Hash $Path; version = $ExpectedVersion; imports = $Imports }
        }

        $WasapiPe = Text $Objdump @('-p',$WasapiCacheDll)
        if ($WasapiPe -notmatch 'file format pei-x86-64') { throw "Audio WASAPI DLL is not Windows x64: $WasapiDll" }
        $WasapiImports = @([regex]::Matches($WasapiPe, 'DLL Name:\s+([^\r\n]+)') |
            ForEach-Object { $_.Groups[1].Value.Trim().ToLowerInvariant() } | Sort-Object -Unique)
        foreach ($Import in $WasapiImports) {
            if ($Import -notin $AllDlls -and $Import -notin $Lock.systemImports -and
                $Import -notmatch '^api-ms-win-crt-[a-z0-9-]+\.dll$') { throw "Unshipped audio WASAPI DLL dependency: $Import" }
        }
        $WasapiHandle = [MeowAudioNativeAudit]::LoadLibraryEx($WasapiCacheDll, [IntPtr]::Zero, 0x900)
        if ($WasapiHandle -eq [IntPtr]::Zero) { throw "Unable to load verified audio WASAPI DLL: $WasapiDll" }
        $Handles.Add($WasapiHandle)
        if ([MeowAudioNativeAudit]::Version($WasapiHandle, 'meow_audio_wasapi_abi_version') -ne [uint32]$Lock.wasapi.abiVersion) {
            throw 'Audio WASAPI DLL ABI version mismatch.'
        }
        if ([MeowAudioNativeAudit]::Text($WasapiHandle, 'meow_audio_wasapi_build_identity') -cne $WasapiIdentity) {
            throw 'Audio WASAPI DLL build identity mismatch.'
        }
        foreach ($ExportName in $Lock.wasapi.exports) {
            $null = [MeowAudioNativeAudit]::Export($WasapiHandle, $ExportName)
        }
        $Files[$WasapiDll] = [ordered]@{ sha256 = Hash $WasapiCacheDll; version = [uint32]$Lock.wasapi.abiVersion; imports = $WasapiImports }
    } finally {
        for ($Index = $Handles.Count - 1; $Index -ge 0; $Index--) { $null = [MeowAudioNativeAudit]::FreeLibrary($Handles[$Index]) }
    }

    $ConfigurationHash = [Security.Cryptography.SHA256]::Create()
    try { $ConfigurationSha256 = ([BitConverter]::ToString($ConfigurationHash.ComputeHash(
        [Text.Encoding]::UTF8.GetBytes($NativeConfiguration)))).Replace('-','').ToLowerInvariant() }
    finally { $ConfigurationHash.Dispose() }

    $FfmpegReceiptName = 'ffmpeg-receipt.json'
    if ($Artifact -ceq $Stage) {
        $FfmpegReceipt = [ordered]@{
            schema = 1; identity = $FfmpegIdentity; architecture = $Lock.architecture; source = $Lock.source
            binding = $Lock.binding; inputs = $FfmpegInputs; configuration = $NativeConfiguration
            configurationSha256 = $ConfigurationSha256
            files = ([ordered]@{})
        }
        foreach ($Dll in $FfmpegDlls) { $FfmpegReceipt.files[$Dll] = $Files[$Dll] }
        Save (Join-Path $Stage $FfmpegReceiptName) (($FfmpegReceipt | ConvertTo-Json -Depth 20) + "`n")
        [IO.Directory]::Move($Stage, $Shared)
    } else {
        $FfmpegReceipt = [IO.File]::ReadAllText((Join-Path $Shared $FfmpegReceiptName)) | ConvertFrom-Json
        if ($FfmpegReceipt.identity -cne $FfmpegIdentity -or $FfmpegReceipt.configurationSha256 -cne $ConfigurationSha256 -or
            @($FfmpegReceipt.files.PSObject.Properties).Count -ne $FfmpegDlls.Count) { throw 'Audio shared artifact receipt mismatch.' }
        foreach ($Dll in $FfmpegDlls) {
            if ($FfmpegReceipt.files.$Dll.sha256 -cne $Files[$Dll].sha256 -or
                $FfmpegReceipt.files.$Dll.version -ne $Files[$Dll].version) { throw "Audio shared artifact changed: $Dll" }
        }
    }

    foreach ($Name in $FfmpegDlls) {
        $SourcePath = Join-Path $Shared $Name; $Destination = Join-Path $Output $Name
        if (-not (Test-Path -LiteralPath $Destination) -or (Hash $SourcePath) -cne (Hash $Destination)) {
            AtomicCopy $SourcePath $Destination
        }
        if ((Hash $SourcePath) -cne (Hash $Destination)) { throw 'Audio artifact copy verification failed.' }
    }
    $WasapiDestination = Join-Path $Output $WasapiDll
    if (-not (Test-Path -LiteralPath $WasapiDestination) -or (Hash $WasapiCacheDll) -cne (Hash $WasapiDestination)) {
        AtomicCopy $WasapiCacheDll $WasapiDestination
    }
    if ((Hash $WasapiCacheDll) -cne (Hash $WasapiDestination)) { throw 'Audio WASAPI artifact copy verification failed.' }

    $ReceiptName = 'build-receipt.json'
    $CombinedReceipt = [ordered]@{
        schema = 1; identity = $FfmpegIdentity; wasapiIdentity = $WasapiIdentity
        architecture = $Lock.architecture; source = $Lock.source; binding = $Lock.binding
        wasapi = $Lock.wasapi; configuration = $NativeConfiguration
        configurationSha256 = $ConfigurationSha256; files = $Files
    }
    AtomicSave (Join-Path $Output $ReceiptName) (($CombinedReceipt | ConvertTo-Json -Depth 20) + "`n")

    $Rows = @($Lock.libraries | ForEach-Object {
        $Dll = "$($_.name)-$($_.major).dll"
        "        new(`"$($_.name)`", `"$Dll`", $($Files[$Dll].version)u, `"$($Files[$Dll].sha256)`"),"
    }) -join "`n"
    AtomicSave (Join-Path $Output 'AudioKernelBuild.g.cs') ("namespace MeowFilm.Audio;`ninternal static class AudioKernelBuild`n{`n" +
        "    internal const string Identity = `"$FfmpegIdentity`";`n" +
        "    internal const string WasapiIdentity = `"$WasapiIdentity`";`n" +
        "    internal const string WasapiFile = `"$WasapiDll`";`n" +
        "    internal const uint WasapiAbiVersion = $($Lock.wasapi.abiVersion)u;`n" +
        "    internal const string WasapiSha256 = `"$($Files[$WasapiDll].sha256)`";`n" +
        "    internal const string Version = `"$($Lock.source.version)`";`n" +
        "    internal const string ReceiptSha256 = `"$(Hash (Join-Path $Output $ReceiptName))`";`n" +
        "    internal const string ConfigurationSha256 = `"$ConfigurationSha256`";`n" +
        "    internal const string License = `"$($Lock.toolchain.license)`";`n" +
        "    internal readonly record struct Library(string Name, string File, uint Version, string Sha256);`n" +
        "    internal static readonly Library[] Libraries =`n    [`n$Rows`n    ];`n}`n")
    Write-Output "audio_kernel_ready=$FfmpegIdentity+$WasapiIdentity"
    Write-Output 'audio_kernel_exit=0'
} finally {
    try {
        if ($StageCreated -and (Test-Path -LiteralPath $Stage)) { Remove-Item -LiteralPath $Stage -Recurse }
    } finally {
        if ($OutputClaim) { $OutputClaim.Dispose() }
        if ($WasapiClaim) { $WasapiClaim.Dispose() }
        $Claim.Dispose()
    }
}
