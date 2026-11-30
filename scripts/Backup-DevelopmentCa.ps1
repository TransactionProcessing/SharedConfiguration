[CmdletBinding()]
param(
    [Parameter()]
    [string] $DataRoot = (Join-Path $env:ProgramData 'Smallstep\DevelopmentCA'),

    [Parameter(Mandatory)]
    [string] $BackupRoot,

    [Parameter()]
    [string] $ServiceName = 'StepCaDevelopment',

    [Parameter()]
    [switch] $SkipBitLockerCheck
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated PowerShell session.'
    }
}

Assert-Administrator

$dataRootPath = [IO.Path]::GetFullPath($DataRoot).TrimEnd('\')
$backupRootPath = [IO.Path]::GetFullPath($BackupRoot).TrimEnd('\')
if (-not (Test-Path -LiteralPath $dataRootPath -PathType Container)) {
    throw "CA data directory does not exist: $dataRootPath"
}
if ($backupRootPath.Equals($dataRootPath, [StringComparison]::OrdinalIgnoreCase) -or
    $backupRootPath.StartsWith($dataRootPath + '\', [StringComparison]::OrdinalIgnoreCase) -or
    $dataRootPath.StartsWith($backupRootPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'BackupRoot and DataRoot must be separate, non-nested directories.'
}

if (-not $SkipBitLockerCheck) {
    $backupVolume = [IO.Path]::GetPathRoot($backupRootPath)
    if ($backupVolume -match '^[A-Za-z]:\\$') {
        $bitLocker = Get-BitLockerVolume -MountPoint $backupVolume -ErrorAction Stop
        if ($bitLocker.VolumeStatus -ne 'FullyEncrypted' -or $bitLocker.ProtectionStatus -ne 'On') {
            throw "Backup volume $backupVolume must have BitLocker encryption enabled and protection on."
        }
    }
    else {
        throw 'BackupRoot must be on a local BitLocker-protected volume.'
    }
}
elseif ($backupRootPath -notmatch '^[A-Za-z]:\\') {
    throw 'BackupRoot must be on a local drive even when the BitLocker check is skipped.'
}

$service = Get-Service -Name $ServiceName -ErrorAction Stop
if ($service.Status -ne 'Running') {
    throw "CA service '$ServiceName' must be running before backup; current status is $($service.Status)."
}

New-Item -ItemType Directory -Path $backupRootPath -Force | Out-Null
$backupPath = Join-Path $backupRootPath (Get-Date -Format 'yyyyMMdd-HHmmss')
New-Item -ItemType Directory -Path $backupPath -ErrorAction Stop | Out-Null

$copySucceeded = $false
try {
    Stop-Service -Name $ServiceName -ErrorAction Stop
    $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))

    & robocopy.exe $dataRootPath $backupPath /E /COPY:DAT /DCOPY:DAT /R:2 /W:2 `
        /XD (Join-Path $dataRootPath 'logs') /XF 'ca-password' 'root_ca_key'
    $copyExitCode = $LASTEXITCODE
    if ($copyExitCode -ge 8) {
        throw "CA data copy failed (robocopy exit $copyExitCode). Do not use this backup."
    }

    & icacls.exe $backupPath /inheritance:r /grant:r `
        '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /T /C | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not restrict backup folder permissions.' }

    $manifestPath = Join-Path $backupPath 'backup-manifest.csv'
    $fileHashes = @(Get-ChildItem -LiteralPath $backupPath -File -Recurse |
        Get-FileHash -Algorithm SHA256)
    $fileHashes |
        Select-Object Hash, @{ Name = 'RelativePath'; Expression = { $_.Path.Substring($backupPath.Length).TrimStart('\') } } |
        Export-Csv -LiteralPath $manifestPath -NoTypeInformation

    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw 'Backup manifest was not created.'
    }
    $copySucceeded = $true
}
finally {
    if ((Get-Service -Name $ServiceName).Status -ne 'Running') {
        Start-Service -Name $ServiceName -ErrorAction Stop
        (Get-Service -Name $ServiceName).WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
    }
}

if ($copySucceeded) {
    Write-Host "Backup created and CA service restarted: $backupPath"
    if ($SkipBitLockerCheck) {
        Write-Warning 'BitLocker verification was skipped. Ensure the backup destination is protected by another approved method.'
    }
    else {
        Write-Host 'The backup is protected by BitLocker on its destination volume.'
    }
    Write-Host 'Keep the manifest with the backup.'
}
