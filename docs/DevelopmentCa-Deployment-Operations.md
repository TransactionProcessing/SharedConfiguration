# Development Smallstep CA deployment and operations

This runbook takes a fresh, dedicated Windows host through initial Smallstep CA setup and the recurring operations for the Transaction Processing development CA. It is written for the repository's `scripts/Setup-DevelopmentCaHost.ps1` implementation. Use it for the development environment; production PKI requires a separately reviewed design.

The detailed procedures are linked below so each task has one authoritative set of steps:

- [Issuance policy and network exposure](DevelopmentCa-Issuance-Policy.md)
- [Client trust, Docker trust, certificate issuance, and renewal](DevelopmentCa-Client-Setup.md)
- [CA backup and restore](DevelopmentCa-Recovery.md)
- [Service recovery and uninstall rollback](DevelopmentCa-Service-Operations.md)
- [Intermediate and root rotation](DevelopmentCa-Rotation.md)

## 1. Prepare the host and change record

Before running setup:

1. Select a dedicated, supported Windows host with a stable DNS name or IPv4 address. Reserve the CA endpoint and port. The examples use `192.168.1.175:8000`; substitute the real endpoint everywhere.
2. Confirm that TCP `8000` can be restricted to approved development networks using an existing firewall, VLAN, VPN, or equivalent control. The setup script binds the listener on all interfaces and does not create Windows Firewall rules. Do not expose it to unapproved networks.
3. Confirm outbound access to WinGet sources and GitHub releases/API is available during setup. WinGet and App Installer must be present. Setup downloads the pinned Smallstep packages and WinSW and verifies package/release integrity before use.
4. Prepare two different removable USB drives with enough free space, dedicated to the offline root key and its backup. They must not contain an existing `Smallstep\DevelopmentRoot` or `Smallstep\DevelopmentRootBackup` directory. Plan secure, separate storage for the drives after setup.
5. Choose exact `step-ca` and Step CLI versions approved for this deployment. The example uses `0.30.2`, matching the repository's current examples; change it only after validating the chosen version. Record the version in the change record.
6. Decide the exact CA DNS names and all server IP/DNS SANs this CA may issue. Defaults permit the CA name, `localhost`, the computer name, and IPs `192.168.1.86` and `192.168.1.163`. The script replaces the authority allow-list with the supplied list, so include every intended identity. Wildcards are not accepted.
7. Arrange an approved protected secret store for three independently generated passphrases: offline root key, online intermediate key, and `dev-admin` provisioner key. The first is needed for future root ceremonies, the second for CA state recovery, and the third for manual administrative issuance. Do not place them in scripts, command arguments, transcripts, or this change record.
8. Record the operator, maintenance window, host name/address, port, versions, allowed SANs, network restriction owner, USB custodians, secret-store locations, and recovery destination.

The setup script requires an elevated PowerShell session. Run it from the repository root on the CA host. If the repository is not present there, securely transfer a reviewed repository checkout first.

## 2. Install and bootstrap the CA

Open PowerShell as Administrator, change to the repository root, and run the command with the selected values:

```powershell
.\scripts\Setup-DevelopmentCaHost.ps1 `
  -StepCaVersion '0.30.2' `
  -StepCliVersion '0.30.2' `
  -CaAddress '192.168.1.175' `
  -AllowedIpAddresses @('192.168.1.86', '192.168.1.163') `
  -Port 8000
```

To permit DNS SANs in addition to the defaults, pass the complete intended set using `-AllowedDnsNames`, for example `-AllowedDnsNames @('orders.dev.example.test', 'payments.dev.example.test')`. Do not add identities that have not been approved. To tune issuance lifetime, use `-DefaultCertificateDuration` and `-MaximumCertificateDuration`; the default and maximum are each 24 hours and the minimum is five minutes.

For a new `DataRoot`, setup prompts the operator to:

1. Select and confirm the drive letter for the root-key USB, then select and confirm a different drive for the backup. Inspect the displayed drive names before confirming.
2. Enter and confirm the three passphrases. Use at least 12 characters. Store each in the approved secret store immediately; setup does not preserve the root/provisioner passphrase files.
3. Disconnect the host from all networks for the root ceremony where practical, then answer `OFFLINE`. `CONNECTED` is available but increases exposure while the root key is being used.
4. Record the displayed SHA-256 root fingerprint somewhere separate from both USB drives and confirm by typing `RECORDED`. The fingerprint is required later to bootstrap clients and verify public root copies.
5. Wait for the script to create and verify the second root-key copy, initialize the online intermediate and provisioners, write issuance policy, and configure the service. When prompted, eject both USB drives and confirm neither remains mounted before the service starts.

Setup installs the Smallstep CLI and CA, creates the `StepCaDevelopment` Windows service under its virtual service identity, applies filesystem ACLs, configures the service to restart after process failure, starts it, and performs HTTPS health and issuance-policy checks. It does not create firewall rules. A nonzero exit or failed health/policy check means setup is incomplete: inspect `C:\ProgramData\Smallstep\DevelopmentCA\logs`, preserve key media and state, and resolve the reported failure before allowing clients to use the CA. Do not rerun over partially created CA data until the script's message or the recovery/operations guide establishes that it is safe.

The default data directory is `C:\ProgramData\Smallstep\DevelopmentCA`. Keep the root key off this host after the ceremony; the online intermediate key belongs here and must remain protected by its ACLs and CA passphrase.

## 3. Verify the installation and establish trust

Do not announce the CA as ready until all these checks pass:

1. Confirm Windows service `StepCaDevelopment` is Running and set to Automatic. Review the WinSW logs in the CA data directory.
2. Confirm setup reports successful health checks for both `https://localhost:8000` and the configured CA URL. Confirm its built-in issuance checks accepted the allowed identities and rejected an unapproved SAN and an excessive certificate duration.
3. On the CA host, independently record the public root fingerprint and copy only `certs\root_ca.crt` and `certs\intermediate_ca.crt` from the data directory. Never distribute private keys. Compare the root fingerprint to the independently recorded ceremony value before distributing the certificate.
4. Install the public root on each Windows client with [Install-DevelopmentCaRoot.ps1](../scripts/Install-DevelopmentCaRoot.ps1), passing the CA URL and independently recorded fingerprint as shown in [client setup](DevelopmentCa-Client-Setup.md). Run elevated because it installs to the Local Machine root store.
5. For Ubuntu/WSL clients, install the verified public root into each distribution's trust store with `Install-DevelopmentCaRoot.sh`. Windows host trust does not automatically apply inside WSL.
6. Build the development Docker base image with `Build-DevelopmentCaDockerImage.ps1`, passing the verified root and recorded fingerprint. The current build helper accepts one root. Rebuild and redeploy dependent application images after a trust change; containers do not inherit the host's trust store.
7. From a Windows client, run the HTTPS validation script against the CA endpoint and a real service endpoint. From a container, run the OpenSSL validation command in [client setup](DevelopmentCa-Client-Setup.md). A 404 is acceptable for the HTTPS script if TLS validation succeeded; certificate-name, trust, or connection errors are failures.
8. Run `scripts/Test-DevelopmentCa.ps1` from a Windows development server with the CA address and public root/intermediate paths. It verifies remote CA health and issuance/chain validation for the approved test IP. It downloads a pinned Step CLI release and removes its temporary files afterward.

Keep the root fingerprint in the approved operational record and provide it to client operators over a channel distinct from the root certificate download. If either value does not match, stop distribution.

## 4. Issue and renew service certificates

Use the normal server-certificate flow in [client setup](DevelopmentCa-Client-Setup.md): bootstrap using the pinned root fingerprint, then issue through the ACME provisioner. Keep each leaf private key on its target host. Manual `dev-admin` issuance should be limited to CA administrators and should not be used to provision unattended services.

For ACME HTTP-01, the CA must reach the target server on TCP port 80 and the challenge path must be served correctly. If port 80 is already owned by a web server, use the documented webroot mode. The CA setup script does not open or validate this network path. Before relying on the certificate, verify its SAN, chain, expiry, and actual presentation by the service.

For unattended renewal, deploy the provided Task Scheduler template and `Renew-DevelopmentServerCertificate.ps1` as described in client setup. Use a separate ACME state directory for each server, protect the password input and output files with ACLs, monitor the task's last-run status and renewal log, and configure the application to reload the replaced certificate or restart safely. A successful renewal script does not prove the service is presenting the new certificate; check the live endpoint.

## 5. Routine monitoring and operations

The repository does not install a monitoring agent or alerting rule. Assign an operator to perform and record these checks at a cadence appropriate for short-lived (24-hour default) certificates:

- Check the Windows service status and recent logs under `C:\ProgramData\Smallstep\DevelopmentCA\logs`.
- Run a CA health check from the CA host and a remote approved Windows client. Investigate any TLS trust, endpoint-name, or connectivity failure.
- Check the certificate renewal task's last result, next run, renewal log, and the expiry and live presentation of each service certificate. Alert before the renewal safety window, not after a certificate expires.
- Confirm the CA's TCP 8000 network restriction remains in force and review any network rule changes.
- Confirm the next backup completed, its manifest hashes verify, the destination remains protected, and the required root USB media are separately stored and accounted for.
- Review issuance records/logs for unexpected SANs, request rates, or failed issuance. CA issuance policy is not a substitute for restricting network access or protecting the `dev-admin` credential.

For a deliberate service crash recovery exercise, use `Manage-DevelopmentCaService.ps1 -Action TestRecovery` during a window when a short interruption is acceptable. It requires explicit `CRASH` confirmation and checks that WinSW restarts the CA process. Do not use this as an unplanned diagnostic step.

## 6. Back up, restore, and roll back

Run `Backup-DevelopmentCa.ps1` elevated on a regular schedule, with the destination on a separate local BitLocker-protected volume and not on either root-key USB. Example:

```powershell
.\scripts\Backup-DevelopmentCa.ps1 -BackupRoot 'E:\Smallstep\DevelopmentCA-Recovery'
```

The script stops the service for a consistent copy, excludes logs, the plaintext service passphrase file, and any root key, writes a SHA-256 manifest, restricts the backup ACL, and restarts the service. Store an additional verified copy in a separately managed protected location. Verify every manifest before relying on a backup; perform a restore exercise in an isolated location. The CA passphrase and `dev-admin` passphrase must be recoverable from the protected secret store, because they are not in this backup.

Follow [Development CA recovery](DevelopmentCa-Recovery.md) for the full restore steps and post-restore test issuance. Follow [service operations](DevelopmentCa-Service-Operations.md) to remove only the service registration and reinstall it while preserving CA state. For an unsuccessful configuration change, restore the preserved configuration/data and confirm health plus test issuance before reopening client access. Do not run `step ca init` over an existing CA data directory.

## 7. Troubleshooting guide

| Symptom | First checks and action |
| --- | --- |
| Setup cannot find WinGet | Install/repair App Installer, open a new elevated PowerShell session, and rerun. Do not manually install unverified binaries into the CA paths. |
| Package or release download fails | Check approved outbound access to WinGet and GitHub release/API endpoints, DNS, proxy policy, and system time. Rerun after connectivity is restored; do not bypass checksum verification. |
| Port 8000 already in use | Identify the listener and confirm whether another CA/service owns the port. Do not stop an unknown process. Choose an approved unused port and use it consistently in setup, firewall rules, clients, and monitoring. |
| Service fails to start | Check `StepCaDevelopment` status and WinSW logs. Verify data paths, service identity ACLs, encrypted intermediate key, and `secrets\ca-password`. Use the recovery procedure if state is damaged. |
| Local health works but remote health fails | Check the CA URL SAN, DNS/IP resolution, routing, and TCP 8000 network restrictions. Confirm clients use the exact endpoint present in the CA HTTPS certificate. |
| TLS reports an untrusted root | Compare the independently recorded SHA-256 fingerprint with the installed root. Install the verified root in the trust store used by that client (Windows, Linux/WSL, or container). |
| Certificate request is denied | Check the requested SAN is in the configured allow-list, duration is within configured bounds, the ACME challenge matches the requested identity, and TCP 80/challenge routing is working. |
| Renewals fail or a service still presents an old certificate | Check Task Scheduler status and renewal log, CA reachability, HTTP-01 path, task identity ACLs, secret source, output file expiry, and the service's certificate reload/restart behavior. |
| CA data is missing or corrupt | Stop changes, preserve the current data directory, and follow the verified-backup restore procedure. Do not initialize over it. |

If these checks do not isolate the cause, preserve logs and the change record, keep client issuance paused if trust or CA state may be wrong, and escalate to the CA owner. Never send private keys or passphrases with diagnostics.

## 8. Operational caveats and evidence

- The CA serves on all interfaces; external network controls are mandatory for restricting access. The setup script does not manage the Windows Firewall.
- The root signing key is offline between ceremonies. The online intermediate key and service passphrase are sensitive CA material and require host ACLs and protected backups/secrets.
- There is no documented/tested CRL or OCSP enforcement across relying services. Do not assume revocation immediately invalidates issued certificates; follow the compromise guidance in [rotation](DevelopmentCa-Rotation.md).
- With a 24-hour certificate lifetime, CA or challenge outages can quickly prevent renewal. A scheduled task alone is not an alerting system.
- Docker images embed the public development root and are specific to this trust environment. Track their rebuild and retirement when the root changes.
- Setup and recovery have not been claimed as rehearsed on a clean Windows/Docker environment by this runbook change. Record the test host/Windows version, container image, tool versions, commands, outcomes, root/intermediate fingerprints, backup manifest verification, renewal proof, outage/recovery result, and operator/date before marking the environment rehearsal complete. Exclude secrets and private keys from evidence.
