# Development CA client setup

These scripts configure trust and request leaf certificates on client machines. They only use the public root and intermediate certificates; never copy the CA's root or intermediate private keys off the CA host.

For planned root rollover and dual-root trust migration across Windows, Linux/WSL, and Docker, follow [Development CA intermediate and root rotation](DevelopmentCa-Rotation.md). The existing single-root install/build examples below do not perform a rollover by themselves.

## Values to collect from the CA host

Copy the public intermediate certificate from `C:\ProgramData\Smallstep\DevelopmentCA\certs`:

- `intermediate_ca.crt`

Obtain the root fingerprint independently from the CA setup record or by running `step certificate fingerprint root_ca.crt` on the CA host. Pass that recorded value to every install/bootstrap script. Do not compute the expected value from the same untrusted copy on the client. The Windows trust installer downloads the public root from the CA over HTTPS and Smallstep bootstrap verifies it against this fingerprint before installation.

The default CA endpoint in the examples is `192.168.1.175:8000`. Replace it if the CA address changes. The approved server IP SANs currently configured on the CA are development `192.168.1.86` and staging `192.168.1.163`.

## Windows trust and HTTPS check — issue #60

Run PowerShell as Administrator to download the public root and add it to the machine-wide Windows root store. The script requires the CA HTTPS URL and independently recorded SHA-256 fingerprint. Smallstep bootstrap validates the downloaded root against the fingerprint before the script installs it, and the script is safe to repeat:

```powershell
.\scripts\Install-DevelopmentCaRoot.ps1 `
  -CaUrl 'https://192.168.1.175:8000' `
  -ExpectedSha256Fingerprint '<recorded-root-fingerprint>'
```

The Step CLI must be available as `step.exe` on `PATH`. To use a specific installed copy, pass `-StepExePath 'C:\tools\step.exe'`. The script uses a temporary Step CLI home and removes the downloaded root after installation.

Check a real service endpoint using the normal operating-system trust behavior. The script does not bypass certificate validation:

```powershell
.\scripts\Test-DevelopmentCaHttps.ps1 -Uri 'https://192.168.1.86:8001/health'
```

Use the actual HTTPS port/path for the service. A service must present a leaf certificate with an IP or DNS SAN matching the URL. Any HTTP status, including 404, proves the TLS handshake completed; certificate, hostname, or connectivity errors fail the check.

## Linux and WSL trust — issue #61

On Ubuntu/Debian (including WSL distributions), copy the public root certificate from the CA host and install the verified copy:

```bash
sudo ./scripts/Install-DevelopmentCaRoot.sh ./root_ca.crt '<recorded-root-fingerprint>'
./scripts/Test-DevelopmentCaHttps.sh 'https://192.168.1.86:8001/health'
```

The trust store is per Linux distribution. WSL's Windows host trust store does not automatically establish trust inside the Linux distribution. Containers also have their own trust store and need an image rebuild after changes.

## Docker image trust — issue #61

Build the shared runtime image with the verified public root passed as a BuildKit secret. Docker must have BuildKit support enabled:

```powershell
.\scripts\Build-DevelopmentCaDockerImage.ps1 `
  -RootCertificatePath 'C:\temp\root_ca.crt' `
  -ExpectedSha256Fingerprint '<recorded-root-fingerprint>' `
  -ImageName 'txnprocbase:development'
```

The Dockerfile installs only the public root into the image trust store. BuildKit keeps the source file out of the build context and the intermediate build layer. The root will be present in the resulting image's trust store, so treat that image as specific to this development CA. Existing application images must be rebuilt from the updated base and restarted/recreated to use the new trust store.

After building, check TLS from the application container (using an endpoint it can reach):

```sh
docker run --rm --entrypoint /bin/sh txnprocbase:development -c \
  "openssl s_client -connect 192.168.1.86:8001 -verify_ip 192.168.1.86 -verify_return_error </dev/null"
```

An `openssl s_client` exit code of zero and `Verify return code: 0 (ok)` confirm the container trusts the chain and the certificate matches the IP. Use `-verify_hostname` instead of `-verify_ip` when connecting by DNS name.

## Bootstrap and issue a server certificate — issue #62

Run on the Windows server that will host the service. The script downloads a pinned Step CLI release into a temporary folder, checks its published SHA-256 checksum, bootstraps against the expected root fingerprint, then uses the CA's ACME provisioner. The CLI's bootstrap state and downloaded binary are temporary and removed after the run.

For the development server, first make sure inbound TCP port 80 can reach the server from the CA host and that no other process is listening on port 80. Then run PowerShell as the account that will manage the certificate files:

```powershell
.\scripts\Request-DevelopmentServerCertificate.ps1 `
  -CaAddress '192.168.1.175' `
  -ServerIpAddress '192.168.1.86' `
  -RootFingerprint '<recorded-root-fingerprint>' `
  -IntermediateCertificatePath 'C:\temp\intermediate_ca.crt' `
  -CertificateDuration '12h' `
  -OutputDirectory 'C:\ProgramData\TransactionProcessing\Certificates\Development'
```

`-CertificateDuration` sets the requested lifetime using Go duration syntax, such as `12h` or `30m`; it defaults to `24h`. The CA enforces its configured minimum and maximum, which are 5 minutes and 24 hours by default. The expiry timestamp is the certificate's issuance time plus the granted lifetime. The default `pfx` output packages the leaf and intermediate certificate into `server.pfx`, prompts for a PFX password, and removes the separate private-key file after packaging. Store the PFX password in the service's secret configuration. Pass `-ServiceIdentity '<Windows service account>'` to grant that identity read access to the generated key file or PFX; the current operator retains read/write access. Use `-OutputFormat pem` for a Linux/container workload; restrict access to `server.key` to the service identity. The script refuses to overwrite existing output files unless `-ForceOverwrite` is specified. With that switch, it verifies and stages the new certificate first, then replaces the existing `server.crt` and selected output file; it removes the obsolete `server.key` or `server.pfx` from the other output format if present.

The default ACME standalone HTTP-01 challenge starts a temporary listener on TCP port 80 on the target server. If a web server already owns port 80, configure it to serve the ACME challenge webroot and pass `-AcmeChallengeMode webroot -AcmeWebRoot '<webroot>'`. The CA must be able to reach the challenge response from its network. ACME is not a way to avoid the required client reachability.

For staging, repeat the same script on the staging server with `-ServerIpAddress '192.168.1.163'` and a separate output directory. Keep each server's private key on that server; never copy it to the CA host or commit it to Git.

## Unattended PEM renewal — issue #64

The renewal job reissues server certificates through ACME. `step ca renew` uses mTLS and is intended for client-auth certificates; use the ACME flow for these server-auth certificates. Each server keeps its own ACME account state in a persistent, access-restricted directory. No `dev-admin` provisioner credential is copied to the server. The renewal script uses PowerShell 7; install it on the target server. It uses an installed `step.exe` if available; otherwise it downloads the pinned Step CLI release, verifies its SHA-256 checksum, and caches it in the protected client-state directory. The first run therefore needs access to GitHub's release API and asset downloads.

The renewal script preserves the format already present in the output directory: `server.key` selects PEM, while `server.pfx` selects PFX. For PFX, `ServiceOptions__KestrelOptions__Password` must contain the PFX password used by the service. The script reuses that value to encrypt the temporary PEM key, creates a replacement PFX, and takes the intermediate certificate from the existing PFX chain. For PEM, the value must be the password that encrypts `server.key`. If setting up a new PFX directory with no existing PFX, pass `-IntermediateCertificatePath` to the renewal script so it can include the intermediate in the PFX.

The renewal script accepts the relevant password either from a protected file (`-PrivateKeyPasswordFile`) or an environment variable (`-PrivateKeyPasswordEnvironmentVariable`). The XML template uses the variable option. The variable must be present in the scheduled task's process environment, such as a machine-level or task-account-level variable. A value injected only into the service process by its service wrapper or application configuration is not automatically available to a separate Task Scheduler process. When sourced from an environment variable, the script writes it briefly to a temporary file with an ACL limited to the task identity, Administrators, and SYSTEM so the Step CLI can read it, then removes that file. Use a protected password file instead if the existing variable is service-process-only.

The script creates the ACME client-state directory on its first run and restricts it to the task identity, local Administrators, and SYSTEM. Keep the configured state path persistent and do not share it between servers. For PEM output, grant the application service identity read access to `server.crt` and `server.key`; for PFX output, grant it read access to `server.pfx`.

The importable template is [DevelopmentCaCertificateRenewal-System.xml](../scripts/DevelopmentCaCertificateRenewal-System.xml). It is configured to run as SYSTEM, whether or not a user is logged on, with highest privileges. The XML identifies the built-in SYSTEM account by SID and omits the `LogonType` element because Task Scheduler's XML importer rejects the `ServiceAccount` value. Import it through **Task Scheduler → Import Task**. Edit the script path, working directory, CA URL, root fingerprint, server identity, local paths, environment variable name, and `StartBoundary` (set it to the current local date/time) before importing. SYSTEM needs read access to the script and Step CLI, and Modify access to the certificate output, client-state, and log directories. Grant the application service identity read access to `server.pfx` for PFX output, or to `server.crt` and `server.key` for PEM output. The template repeats every five minutes, ignores overlapping runs, and starts a missed run when available. Use a separate task and ACME state directory on each server. The sample action is:

```powershell
pwsh.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\path\to\SharedConfiguration\scripts\Renew-DevelopmentServerCertificate.ps1 `
  -CaUrl 'https://192.168.1.175:8000' `
  -RootFingerprint '<recorded-root-fingerprint>' `
  -ServerIdentity '192.168.1.86' `
  -OutputDirectory 'C:\ProgramData\TransactionProcessing\Certificates\Development' `
  -PrivateKeyPasswordEnvironmentVariable 'CERTIFICATE_KEY_PASSWORD' `
  -ClientStateDirectory 'C:\ProgramData\TransactionProcessing\Certificates\Development\step-state' `
  -LogPath 'C:\ProgramData\TransactionProcessing\Certificates\Development\renewal.log'
```

To use a protected password file instead, replace the environment-variable argument with `-PrivateKeyPasswordFile 'C:\path\to\key-password.txt'`.

The script checks expiry on every run and renews within the last eight hours by default (`-RenewBefore` can change this). It stages and validates the replacement before moving the current pair aside. A failed CA request leaves the current pair in place, records the error, and the next scheduled run retries. Check `renewal.log` and the Task Scheduler last-run status when diagnosing failures. Standalone HTTP-01 requires port 80 to be free and reachable from the CA. Use `-AcmeChallengeMode webroot -AcmeWebRoot '<webroot>'` if an existing web server serves the challenge path.

After renewal, the service must reload the certificate files to start presenting the new certificate. Configure an application-specific reload mechanism or restart policy; this shared repository cannot safely choose how each service reloads TLS material. Renewal only works while the CA and ACME challenge path are reachable. With a 24-hour certificate and the default 8-hour threshold, prolonged outages can still cause expiry, so monitor the task and certificate expiry.

## Scope and follow-up

These scripts establish OS trust, build a trusted development base image, test HTTPS validation, issue a service leaf certificate, and provide an unattended ACME PEM renewal job. They do not change a service's Kestrel/application configuration or configure its TLS reload behavior. Those changes belong in each service repository and must be completed before the service itself is considered HTTPS-enabled. The service certificates default to a 24-hour lifetime (customizable with `-CertificateDuration`).

