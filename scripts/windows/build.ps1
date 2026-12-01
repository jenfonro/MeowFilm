param(
    [ValidateSet('Debug','Release')][string]$Configuration = 'Release',
    [switch]$FrameworkDependent,
    [switch]$Installer
)
if ($Installer -and ($Configuration -ne 'Release' -or $FrameworkDependent)) {
    throw 'Windows installers require Release, self-contained win-x64. Remove -FrameworkDependent and use -Configuration Release.'
}
. (Join-Path $PSScriptRoot 'environment.ps1')
New-WindowsDirectory $WindowsTmpRoot -Owner $WindowsRoot | Out-Null
$LockPath = Assert-WindowsPath -Owner $WindowsTmpRoot -Path (Join-Path $WindowsTmpRoot 'build.lock')
$BuildLock = Enter-WindowsLock $LockPath
Push-Location $WindowsAppRoot
try {
    & (Join-Path $PSScriptRoot 'bootstrap.ps1')
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    . (Join-Path $PSScriptRoot 'install.ps1')
    if ($Installer) {
        . (Join-Path $PSScriptRoot 'build-installer.ps1')
        # Fail before publishing if Inno is unavailable. Ordinary builds never resolve it.
        $InstallerCompiler = Resolve-WindowsInstallerCompiler
    }
    $DataIdentity = 'aggregate' # Current wire/data identity, not a product selector.
    $Project = Join-Path $WindowsAppRoot 'app\MeowFilm.Windows.App.csproj'
    if (-not (Test-Path -LiteralPath $Project -PathType Leaf)) { throw 'The native Windows App entry is missing.' }
    Invoke-WindowsTool $WindowsNode @((Join-Path $PSScriptRoot 'verify-app-structure.mjs'))
    Invoke-WindowsTool $WindowsPython @('-X', 'utf8', '-I', '-B', (Join-Path $WindowsRoot 'scripts\storage\generate-schema.py'), '--check')
    $InputHash = Invoke-WindowsTool $WindowsNode @((Join-Path $PSScriptRoot 'input-fingerprint.mjs'))
    $SelfContained = (-not $FrameworkDependent).ToString().ToLowerInvariant()
    $Rid = 'win-x64'
    $PublishProperties = @("-p:Configuration=$Configuration", "-p:RuntimeIdentifier=$Rid",
        "-p:SelfContained=$SelfContained", '-p:TargetLatestRuntimePatch=true')
    Invoke-WindowsTool $WindowsDotnet (@('restore', $Project, '--locked-mode', '--configfile', $WindowsNuGetConfig) +
        $PublishProperties + @('-nodeReuse:false', '-p:ExcludeRestorePackageImports=true'))
    $Output = Assert-WindowsPath -Owner $WindowsTmpRoot -Path (Join-Path $WindowsTmpRoot 'publish')
    if (Test-Path -LiteralPath $Output) { Remove-Item -LiteralPath $Output -Recurse -Force }
    New-WindowsDirectory $Output | Out-Null
    # Use MSBuild's resolved publish closure, not a recursive copy of a reused
    # bin directory that can retain assemblies from a previously enabled module.
    # Only a complete checked staging tree replaces the fixed local installation.
    $PublishItems = Join-Path $WindowsTmpRoot 'publish-items.json'
    Invoke-WindowsTool $WindowsDotnet (@('publish', $Project, '--no-restore') + $PublishProperties + @(
        '--output', $Output, '--nologo', '-nodeReuse:false', '-p:UseSharedCompilation=false',
        '-getItem:ResolvedFileToPublish', "-getResultOutputFile:$PublishItems"))
    $Runtime = Join-Path $Output 'runtime'
    Invoke-WindowsTool $WindowsNode @((Join-Path $PSScriptRoot 'package-runtime.mjs'), '--product', $DataIdentity, '--output', $Runtime, '--node', $WindowsNode)
    $Licenses = Join-Path $Output 'licenses'
    Invoke-WindowsTool $WindowsNode @((Join-Path $PSScriptRoot 'package-licenses.mjs'), '--output', $Licenses)
    $LicensesHash = (Get-FileHash -LiteralPath (Join-Path $Licenses 'licenses-manifest.json') -Algorithm SHA256).Hash.ToLowerInvariant()
    $ProjectVerification = Invoke-WindowsTool $WindowsNode (@((Join-Path $PSScriptRoot 'verify-projects.mjs'),
        '--build', $Output, '--identity', $DataIdentity, '--publish-items', $PublishItems) + $PublishProperties)
    if (-not $FrameworkDependent -and
        (-not (Test-Path -LiteralPath (Join-Path $Output 'coreclr.dll')))) {
        throw 'Self-contained .NET runtime is missing.'
    }
    $RuntimeVersion = ($ProjectVerification | ConvertFrom-Json).runtimeVersion
    $FinalHash = Invoke-WindowsTool $WindowsNode @((Join-Path $PSScriptRoot 'input-fingerprint.mjs'))
    if ($FinalHash -ne $InputHash) { throw 'Code inputs changed during this build; output is not a stable candidate.' }
    $Result = [ordered]@{
        schemaVersion = 1; application = 'meowfilm'; dataIdentity = $DataIdentity; configuration = $Configuration
        sdk = (Invoke-WindowsTool $WindowsDotnet @('--version')); node = $WindowsNodeVersion
        codeInputSha256 = $InputHash
        gitHead = (Invoke-WindowsTool $WindowsGit @('-C', $WindowsRoot, 'rev-parse', 'HEAD'))
        createdAt = (Get-Date -Format o)
        output = $WindowsBuildRoot
        status = 'built-not-accepted'
        selfContained = (-not $FrameworkDependent)
        runtimeVersion = $RuntimeVersion
        runtimeIdentifier = $Rid
        licensesManifestSha256 = $LicensesHash
        redistributionPermissionVerified = $false
    }
    [IO.File]::WriteAllText((Join-Path $Output 'build-result.json'), ($Result | ConvertTo-Json -Depth 5) + "`n", [Text.UTF8Encoding]::new($false))
    if ($Installer) {
        $InstallerCandidate = New-WindowsInstaller -Payload $Output -Compiler $InstallerCompiler
        $FinalHash = Invoke-WindowsTool $WindowsNode @((Join-Path $PSScriptRoot 'input-fingerprint.mjs'))
        if ($FinalHash -ne $InputHash) { throw 'Code inputs changed during installer compilation; the previous installer was retained.' }
    }
    Install-WindowsBuild
    if ($Installer) { Publish-WindowsInstaller -Candidate $InstallerCandidate }
    $Result | ConvertTo-Json -Depth 5
}
finally { Pop-Location; $BuildLock.Dispose() }
