[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^https://')]
    [string] $CaUrl,

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-fA-F0-9:]{64,95}$')]
    [string] $RootFingerprint,

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-zA-Z0-9.-]+$')]
    [string] $ServerIdentity,

    [Parameter(Mandatory)]
    [string] $OutputDirectory,

    [Parameter()]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $PrivateKeyPasswordFile,

    [Parameter()]
    [ValidatePattern('^[A-Za-z_][A-Za-z0-9_]*$')]
    [string] $PrivateKeyPasswordEnvironmentVariable,

    [Parameter(Mandatory)]
    [string] $ClientStateDirectory,

    [Parameter()]
    [string] $StepExePath = (Join-Path $env:ProgramFiles 'Smallstep\step-ca\0.30.2\step.exe'),

    [Parameter()]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string] $StepCliVersion = '0.30.2',

    [Parameter()]
    [ValidatePattern('^\d+(s|m|h)$')]
    [string] $CertificateDuration = '24h',

    [Parameter()]
    [ValidatePattern('^\d+(s|m|h)$')]
    [string] $RenewBefore = '8h',

    [Parameter()]
    [ValidateSet('standalone', 'webroot')]
    [string] $AcmeChallengeMode = 'standalone',

    [Parameter()]
    [string] $AcmeWebRoot,

    [Parameter()]
    [string] $IntermediateCertificatePath,

    [Parameter()]
    [string] $LogPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$previousStepPath = $env:STEPPATH
$clientStatePath = [IO.Path]::GetFullPath($ClientStateDirectory)
$destination = [IO.Path]::GetFullPath($OutputDirectory)
$certificatePath = Join-Path $destination 'server.crt'
$keyPath = Join-Path $destination 'server.key'
$pfxPath = Join-Path $destination 'server.pfx'
$stagingDirectory = Join-Path $destination ('.renewal-' + [guid]::NewGuid().ToString('N'))
$oldCertificate = Join-Path $stagingDirectory 'previous.crt'
$oldKey = Join-Path $stagingDirectory 'previous.key'
$oldPfx = Join-Path $stagingDirectory 'previous.pfx'
$installedCertificate = $false
$installedKey = $false
$installedPfx = $false
$replacementStarted = $false
$newCertificateInstalled = $false
$newKeyInstalled = $false
$newPfxInstalled = $false
$temporaryPrivateKeyPasswordFile = $null
$effectivePrivateKeyPasswordFile = $PrivateKeyPasswordFile

function Write-RenewalLog {
    param([Parameter(Mandatory)][string] $Message)
    $line = '{0:u} {1}' -f [DateTime]::UtcNow, $Message
    Write-Host $line
    if ($LogPath) {
        try {
            Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
            return
        }
        catch {
            $fallbackLogPath = Join-Path $env:TEMP 'DevelopmentCaCertificateRenewal.log'
            Add-Content -LiteralPath $fallbackLogPath -Value ("{0} [configured log failed: {1}]" -f $line, $_.Exception.Message) -Encoding UTF8
        }
    }
}

function Get-StepCliExecutable {
    param(
        [Parameter(Mandatory)][string] $RequestedPath,
        [Parameter(Mandatory)][string] $Version,
        [Parameter(Mandatory)][string] $CacheDirectory
    )

    if ($RequestedPath -and (Test-Path -LiteralPath $RequestedPath -PathType Leaf)) {
        return [IO.Path]::GetFullPath($RequestedPath)
    }
    $pathCommand = Get-Command 'step.exe' -ErrorAction SilentlyContinue
    if ($pathCommand) { return $pathCommand.Source }

    $cachedExecutable = Join-Path $CacheDirectory 'bin\step.exe'
    if (Test-Path -LiteralPath $cachedExecutable -PathType Leaf) { return $cachedExecutable }

    $temporaryDirectory = Join-Path $env:TEMP ("step-cli-renewal-{0}" -f [guid]::NewGuid())
    New-Item -ItemType Directory -Path $temporaryDirectory | Out-Null
    $archiveName = "step_windows_${Version}_amd64.zip"
    $releaseTag = "v$Version"
    try {
        Write-RenewalLog "Downloading pinned Step CLI $Version for the first run."
        $headers = @{ 'User-Agent' = 'TransactionProcessing-Development-CA-Renewal' }
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/smallstep/cli/releases/tags/$releaseTag" -Headers $headers
        $archive = $release.assets | Where-Object { $_.name -eq $archiveName } | Select-Object -First 1
        $checksums = $release.assets | Where-Object { $_.name -eq 'checksums.txt' } | Select-Object -First 1
        if (-not $archive -or -not $checksums) { throw "The official Step CLI release $releaseTag is missing expected assets." }

        $archivePath = Join-Path $temporaryDirectory $archiveName
        $checksumsPath = Join-Path $temporaryDirectory 'checksums.txt'
        Invoke-WebRequest -Uri $archive.browser_download_url -OutFile $archivePath -UseBasicParsing
        Invoke-WebRequest -Uri $checksums.browser_download_url -OutFile $checksumsPath -UseBasicParsing
        $checksumPattern = '(?im)^(?<hash>[a-f0-9]{64})\s+\*?' + [regex]::Escape($archiveName) + '\s*$'
        $checksumMatch = [regex]::Match([IO.File]::ReadAllText($checksumsPath), $checksumPattern)
        if (-not $checksumMatch.Success) { throw "No SHA-256 checksum was published for $archiveName." }
        $actualHash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash
        if ($actualHash -ne $checksumMatch.Groups['hash'].Value.ToUpperInvariant()) {
            throw 'Step CLI archive checksum mismatch.'
        }

        $extractDirectory = Join-Path $temporaryDirectory 'extracted'
        Expand-Archive -LiteralPath $archivePath -DestinationPath $extractDirectory
        $stepFiles = @(Get-ChildItem -LiteralPath $extractDirectory -Filter 'step.exe' -File -Recurse)
        if ($stepFiles.Count -ne 1) { throw "Expected exactly one step.exe in the release; found $($stepFiles.Count)." }

        $cacheBin = Join-Path $CacheDirectory 'bin'
        New-Item -ItemType Directory -Path $cacheBin -Force | Out-Null
        Copy-Item -LiteralPath $stepFiles[0].FullName -Destination $cachedExecutable -Force
        Write-RenewalLog "Cached Step CLI at $cachedExecutable."
        return $cachedExecutable
    }
    finally {
        Remove-Item -LiteralPath $temporaryDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Export-PfxIntermediateCertificate {
    param(
        [Parameter(Mandatory)][string] $PfxPath,
        [Parameter(Mandatory)][string] $CertificatePath,
        [Parameter(Mandatory)][string] $PasswordFile,
        [Parameter(Mandatory)][string] $OutputPath
    )

    $pfxPassword = [IO.File]::ReadAllText($PasswordFile).TrimEnd("`r", "`n")
    $certificates = [Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
    $leaf = $null
    try {
        $certificates.Import($PfxPath, $pfxPassword,
            [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
        $leaf = Import-PemCertificateOnly -Path $CertificatePath
        $intermediate = $null
        foreach ($certificate in $certificates) {
            if ($certificate.Subject -ne $leaf.Issuer) { continue }
            $basicConstraintsExtension = $certificate.Extensions |
                Where-Object { $_.Oid.Value -eq '2.5.29.19' } |
                Select-Object -First 1
            if (-not $basicConstraintsExtension) { continue }
            $basicConstraints = [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new(
                $basicConstraintsExtension, $basicConstraintsExtension.Critical)
            if ($basicConstraints.CertificateAuthority) {
                $intermediate = $certificate
                break
            }
        }
        if (-not $intermediate) {
            throw 'The existing PFX does not contain the issuing intermediate certificate.'
        }

        $pem = "-----BEGIN CERTIFICATE-----`r`n" +
            [Convert]::ToBase64String($intermediate.RawData, [Base64FormattingOptions]::InsertLineBreaks) +
            "`r`n-----END CERTIFICATE-----`r`n"
        [IO.File]::WriteAllText($OutputPath, $pem, [Text.UTF8Encoding]::new($false))
    }
    finally {
        if ($leaf) { $leaf.Dispose() }
        foreach ($certificate in $certificates) { $certificate.Dispose() }
        $pfxPassword = $null
    }
}

function Import-PemCertificateOnly {
    param([Parameter(Mandatory)][string] $Path)

    $pem = [IO.File]::ReadAllText($Path)
    $certificateMatch = [regex]::Match($pem,
        '-----BEGIN CERTIFICATE-----\s*(?<data>[A-Za-z0-9+/=\s]+?)\s*-----END CERTIFICATE-----')
    if (-not $certificateMatch.Success) { throw "No PEM certificate block was found in $Path." }
    $derBytes = [Convert]::FromBase64String($certificateMatch.Groups['data'].Value)
    return [Security.Cryptography.X509Certificates.X509Certificate2]::new($derBytes)
}

try {
    Write-RenewalLog 'Starting certificate renewal check.'
    if ($AcmeChallengeMode -eq 'webroot' -and -not $AcmeWebRoot) {
        throw '-AcmeWebRoot is required when -AcmeChallengeMode is webroot.'
    }
    if ($AcmeWebRoot -and -not (Test-Path -LiteralPath $AcmeWebRoot -PathType Container)) {
        throw "ACME webroot directory does not exist: $AcmeWebRoot"
    }
    if ([bool]$PrivateKeyPasswordFile -eq [bool]$PrivateKeyPasswordEnvironmentVariable) {
        throw 'Specify exactly one of -PrivateKeyPasswordFile or -PrivateKeyPasswordEnvironmentVariable.'
    }
    if ($PrivateKeyPasswordFile -and -not (Test-Path -LiteralPath $PrivateKeyPasswordFile -PathType Leaf)) {
        throw "Private key password file does not exist: $PrivateKeyPasswordFile"
    }
    if ($IntermediateCertificatePath -and -not (Test-Path -LiteralPath $IntermediateCertificatePath -PathType Leaf)) {
        throw "Intermediate certificate file does not exist: $IntermediateCertificatePath"
    }
    if (-not (Test-Path -LiteralPath $OutputDirectory -PathType Container)) {
        throw "Certificate output directory does not exist: $OutputDirectory"
    }

    New-Item -ItemType Directory -Path $clientStatePath -Force | Out-Null
    $clientStateAcl = Get-Acl -LiteralPath $clientStatePath
    $clientStateAcl.SetAccessRuleProtection($true, $false)
    foreach ($accessRule in @($clientStateAcl.Access)) {
        $clientStateAcl.RemoveAccessRuleSpecific($accessRule)
    }
    $stateInheritance = [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
        [Security.AccessControl.InheritanceFlags]::ObjectInherit
    $statePropagation = [Security.AccessControl.PropagationFlags]::None
    $stateAllow = [Security.AccessControl.AccessControlType]::Allow
    $clientStateAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.WindowsIdentity]::GetCurrent().Name,
        [Security.AccessControl.FileSystemRights]::FullControl,
        $stateInheritance, $statePropagation, $stateAllow))
    $clientStateAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.SecurityIdentifier]::new('S-1-5-18'),
        [Security.AccessControl.FileSystemRights]::FullControl,
        $stateInheritance, $statePropagation, $stateAllow))
    $clientStateAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'),
        [Security.AccessControl.FileSystemRights]::FullControl,
        $stateInheritance, $statePropagation, $stateAllow))
    Set-Acl -LiteralPath $clientStatePath -AclObject $clientStateAcl
    $env:STEPPATH = $clientStatePath

    $stepExe = Get-StepCliExecutable -RequestedPath $StepExePath -Version $StepCliVersion -CacheDirectory $clientStatePath
    $rootCertificatePath = Join-Path $env:STEPPATH 'certs\root_ca.crt'
    if (-not (Test-Path -LiteralPath $rootCertificatePath -PathType Leaf)) {
        Write-RenewalLog "Bootstrapping CA trust for $CaUrl."
        & $stepExe ca bootstrap --ca-url $CaUrl --fingerprint ($RootFingerprint -replace ':', '')
        if ($LASTEXITCODE -ne 0) { throw "CA bootstrap failed with exit code $LASTEXITCODE." }
    }

    $expectedFingerprint = $RootFingerprint -replace ':', ''
    $actualFingerprint = (& $stepExe certificate fingerprint $rootCertificatePath | Out-String).Trim() -replace ':', ''
    if ($LASTEXITCODE -ne 0 -or $actualFingerprint -ine $expectedFingerprint) {
        throw 'The persisted root certificate does not match the independently supplied fingerprint.'
    }

    $certificateExists = Test-Path -LiteralPath $certificatePath -PathType Leaf
    $keyExists = Test-Path -LiteralPath $keyPath -PathType Leaf
    $pfxExists = Test-Path -LiteralPath $pfxPath -PathType Leaf
    if ($keyExists -and $pfxExists) {
        throw 'Both server.key and server.pfx exist; remove the unused format before enabling automatic renewal.'
    }
    $certificateFormat = if ($pfxExists) { 'pfx' } elseif ($keyExists) { 'pem' } else { 'pfx' }
    if ($certificateExists -and -not ($keyExists -or $pfxExists)) {
        throw 'server.crt exists without server.key or server.pfx; refusing to overwrite an incomplete certificate.'
    }
    if (($keyExists -or $pfxExists) -and -not $certificateExists) {
        throw 'A private key or PFX exists without server.crt; refusing to overwrite an incomplete certificate.'
    }

    $shouldRenew = $true
    if ($certificateExists -and ($keyExists -or $pfxExists)) {
        $certificate = Import-PemCertificateOnly -Path $certificatePath
        try {
            $remaining = $certificate.NotAfter.ToUniversalTime() - [DateTime]::UtcNow
            $renewBeforeSpan = [TimeSpan]::Parse('00:00:00')
            if ($RenewBefore -match '^(\d+)(s|m|h)$') {
                $amount = [double]$Matches[1]
                $renewBeforeSpan = switch ($Matches[2]) {
                    's' { [TimeSpan]::FromSeconds($amount) }
                    'm' { [TimeSpan]::FromMinutes($amount) }
                    'h' { [TimeSpan]::FromHours($amount) }
                }
            }
            if ($remaining -gt $renewBeforeSpan) {
                Write-RenewalLog ("Certificate is current; expires {0:u}, renewal starts within {1}." -f $certificate.NotAfter.ToUniversalTime(), $RenewBefore)
                $shouldRenew = $false
            }
            else {
                Write-RenewalLog ("Certificate expires {0:u}; attempting renewal." -f $certificate.NotAfter.ToUniversalTime())
            }
        }
        finally {
            $certificate.Dispose()
        }
    }
    else {
        Write-RenewalLog ("No existing {0} certificate exists; requesting the initial ACME certificate." -f $certificateFormat.ToUpperInvariant())
    }

    if (-not $shouldRenew) { return }

    New-Item -ItemType Directory -Path $stagingDirectory | Out-Null
    $stagedCertificate = Join-Path $stagingDirectory 'server.crt'
    $stagedKey = Join-Path $stagingDirectory 'server.key'
    $stagedPfx = Join-Path $stagingDirectory 'server.pfx'
    $stagedIntermediate = Join-Path $stagingDirectory 'intermediate.crt'
    if ($PrivateKeyPasswordEnvironmentVariable) {
        $privateKeyPassword = [Environment]::GetEnvironmentVariable($PrivateKeyPasswordEnvironmentVariable, 'Process')
        if ([string]::IsNullOrEmpty($privateKeyPassword)) {
            throw "Environment variable $PrivateKeyPasswordEnvironmentVariable is not set in the scheduled task process."
        }

        $temporaryPrivateKeyPasswordFile = Join-Path $env:TEMP ("step-key-password-{0}.txt" -f [guid]::NewGuid())
        New-Item -ItemType File -Path $temporaryPrivateKeyPasswordFile | Out-Null
        $passwordAcl = [Security.AccessControl.FileSecurity]::new()
        $passwordAcl.SetAccessRuleProtection($true, $false)
        $passwordAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.WindowsIdentity]::GetCurrent().Name, 'Read', 'Allow'))
        $passwordAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new('S-1-5-18'), 'FullControl', 'Allow'))
        $passwordAcl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'), 'FullControl', 'Allow'))
        Set-Acl -LiteralPath $temporaryPrivateKeyPasswordFile -AclObject $passwordAcl
        [IO.File]::WriteAllText($temporaryPrivateKeyPasswordFile, $privateKeyPassword, [Text.UTF8Encoding]::new($false))
        $privateKeyPassword = $null
        $effectivePrivateKeyPasswordFile = $temporaryPrivateKeyPasswordFile
    }

    if ($IntermediateCertificatePath) {
        Copy-Item -LiteralPath $IntermediateCertificatePath -Destination $stagedIntermediate
    }
    elseif ($certificateFormat -eq 'pfx' -and $pfxExists) {
        Export-PfxIntermediateCertificate -PfxPath $pfxPath -CertificatePath $certificatePath `
            -PasswordFile $effectivePrivateKeyPasswordFile -OutputPath $stagedIntermediate
    }
    else {
        throw 'The intermediate certificate is required for chain verification. Supply -IntermediateCertificatePath or retain it in the existing PFX.'
    }
    & $stepExe certificate verify $stagedIntermediate --roots $rootCertificatePath
    if ($LASTEXITCODE -ne 0) { throw 'The intermediate certificate does not verify to the pinned CA root.' }

    $arguments = @(
        'ca', 'certificate', $ServerIdentity, $stagedCertificate, $stagedKey,
        '--provisioner', 'acme', '--ca-url', $CaUrl, '--root', $rootCertificatePath,
        '--san', $ServerIdentity, "--not-after=$CertificateDuration",
        '--password-file', $effectivePrivateKeyPasswordFile
    )
    if ($AcmeChallengeMode -eq 'webroot') { $arguments += @('--webroot', $AcmeWebRoot) }
    else { $arguments += '--standalone' }

    Write-RenewalLog "Requesting an ACME certificate for $ServerIdentity."
    & $stepExe @arguments
    if ($LASTEXITCODE -ne 0) { throw "ACME certificate issuance failed with exit code $LASTEXITCODE." }
    & $stepExe certificate verify $stagedCertificate --roots $stagedIntermediate --host $ServerIdentity
    if ($LASTEXITCODE -ne 0) { throw 'The staged certificate did not verify to the intermediate for the requested identity.' }

    if ($certificateFormat -eq 'pfx') {
        $pfxArguments = @('certificate', 'p12', $stagedPfx, $stagedCertificate, $stagedKey,
            '--password-file', $effectivePrivateKeyPasswordFile, '--ca', $stagedIntermediate, '--force')
        & $stepExe @pfxArguments
        if ($LASTEXITCODE -ne 0) { throw "PFX packaging failed with exit code $LASTEXITCODE." }
        Remove-Item -LiteralPath $stagedKey -Force
    }

    $replacementStarted = $true
    if (Test-Path -LiteralPath $certificatePath -PathType Leaf) {
        Move-Item -LiteralPath $certificatePath -Destination $oldCertificate
        $installedCertificate = $true
    }
    if (Test-Path -LiteralPath $keyPath -PathType Leaf) {
        Move-Item -LiteralPath $keyPath -Destination $oldKey
        $installedKey = $true
    }
    if (Test-Path -LiteralPath $pfxPath -PathType Leaf) {
        Move-Item -LiteralPath $pfxPath -Destination $oldPfx
        $installedPfx = $true
    }
    Move-Item -LiteralPath $stagedCertificate -Destination $certificatePath
    $newCertificateInstalled = $true
    if ($certificateFormat -eq 'pfx') {
        Move-Item -LiteralPath $stagedPfx -Destination $pfxPath
        $newPfxInstalled = $true
        Write-RenewalLog 'Certificate and password-protected PFX were renewed successfully.'
    }
    else {
        Move-Item -LiteralPath $stagedKey -Destination $keyPath
        $newKeyInstalled = $true
        Write-RenewalLog 'Certificate and PEM private key were renewed successfully.'
    }
}
catch {
    if ($replacementStarted) {
        if ($newCertificateInstalled) { Remove-Item -LiteralPath $certificatePath -Force -ErrorAction SilentlyContinue }
        if ($newKeyInstalled) { Remove-Item -LiteralPath $keyPath -Force -ErrorAction SilentlyContinue }
        if ($newPfxInstalled) { Remove-Item -LiteralPath $pfxPath -Force -ErrorAction SilentlyContinue }
    }
    if ($installedCertificate -and (Test-Path -LiteralPath $oldCertificate -PathType Leaf)) {
        Move-Item -LiteralPath $oldCertificate -Destination $certificatePath -Force
    }
    if ($installedKey -and (Test-Path -LiteralPath $oldKey -PathType Leaf)) {
        Move-Item -LiteralPath $oldKey -Destination $keyPath -Force
    }
    if ($installedPfx -and (Test-Path -LiteralPath $oldPfx -PathType Leaf)) {
        Move-Item -LiteralPath $oldPfx -Destination $pfxPath -Force
    }
    Write-RenewalLog ("Renewal failed: {0}" -f $_.Exception.Message)
    throw
}
finally {
    if ($temporaryPrivateKeyPasswordFile -and (Test-Path -LiteralPath $temporaryPrivateKeyPasswordFile)) {
        Remove-Item -LiteralPath $temporaryPrivateKeyPasswordFile -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $stagingDirectory -Recurse -Force -ErrorAction SilentlyContinue
    if ($null -eq $previousStepPath) { Remove-Item Env:\STEPPATH -ErrorAction SilentlyContinue }
    else { $env:STEPPATH = $previousStepPath }
}
