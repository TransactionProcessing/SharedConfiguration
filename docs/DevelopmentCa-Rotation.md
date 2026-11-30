# Development CA intermediate and root rotation

This runbook defines a planned rollover for the development Smallstep CA. It is deliberately a maintenance procedure: the repository does not automate CA key rotation, and the steps have not been exercised against the production development CA. Rehearse them with a disposable CA and client set before scheduling the live change.

The current deployment has an offline root key on two separately stored USB backups and an online intermediate key under `C:\ProgramData\Smallstep\DevelopmentCA`. `step-ca` serves leaf certificates from the intermediate. Windows machines and Docker images trust the root certificate; they should not need the intermediate in their trust stores.

## Operating rules

- Schedule a maintenance window and name a CA operator and a client rollout owner. Record the current CA URL, Step CA/CLI versions, root fingerprint, intermediate certificate fingerprint and expiry, allowed SANs, leaf lifetime, and all certificate consumers.
- Protect the current CA with a verified online-state backup using [Development CA recovery](DevelopmentCa-Recovery.md). Preserve the offline root-key media separately. Never put a root or intermediate private key in source control, a client, a container image, or an ordinary backup.
- Keep the existing root and intermediate available until the rollback window has passed and all old-chain leaf certificates have expired or been replaced.
- Revoking an intermediate does not instantly invalidate certificates at every TLS client. This deployment has no documented, tested client revocation enforcement or CRL/OCSP distribution. Treat compromise as an incident: stop issuance, isolate the CA, replace the affected CA key/chain, distribute replacement trust, replace leaf certificates, and verify consumer behavior. Do not claim revocation is effective unless each consumer's enforcement has been tested.
- The examples below use placeholders. Do not run them verbatim against the live CA. Confirm exact CLI flags with the pinned Step CLI version and rehearse the entire ceremony first.

## Intermediate rollover under the existing root

Use this for an expiring intermediate or planned intermediate-key replacement when the root key remains trusted and uncompromised. This retains the root fingerprint, so root trust distribution is not required.

### Prepare and issue the replacement

1. Choose a maintenance window. Confirm both offline root-key copies are present and match the recorded manifest and root certificate fingerprint. Confirm the old CA backup restores successfully in a separate recovery location. If the root key is missing or does not match, stop; do not improvise a new chain under this procedure.
2. Create a new intermediate key and CSR on the CA host or an approved protected signing workstation. Restrict the key to the CA service and administrators. Use the pinned Step CLI's `step certificate create --profile intermediate-ca ... --csr` form, then sign that CSR with the existing offline root using the documented Smallstep intermediate-CA workflow. Keep the root media offline except for the signing ceremony. Transfer only the CSR in and the signed public certificate out.
3. Verify the new intermediate's issuer, CA constraints, key usage, validity window, and signature chain to the existing root. Record its SHA-256 fingerprint. Ensure its validity covers the planned operation and that the root remains valid for the entire overlap and leaf-cert lifetime.
4. Stage a complete replacement CA data/configuration directory from a verified copy. Point `ca.json` at the existing root certificate and the new intermediate certificate/key. Preserve the current SAN allow-list, certificate lifetime claims, ACME and `dev-admin` provisioners, database, service identity, and ACLs. Do not overwrite the only live copy. Keep the replacement intermediate key encrypted with a newly recorded CA-key passphrase and recreate the service passphrase file using the recovery procedure.
5. Validate the staged configuration offline with the pinned `step-ca` binary and inspect the config diff. Confirm only the intended key/certificate paths and any required version-compatible metadata changed.

Smallstep's documented `step certificate create --profile intermediate-ca` workflow supports creating a new intermediate from an existing CA. Use its [intermediate CA tutorial](https://smallstep.com/docs/tutorials/intermediate-ca-new-ca/) for exact version-appropriate command syntax. This repository's setup script is not a rotation tool: rerunning it against live data reapplies policy and service configuration and must not be used to replace the online intermediate in place.

### Cut over, validate, and retire

1. Stop new issuance by scheduling the outage and stopping the current service. Preserve the current data directory intact under a timestamped name. Switch the service to the staged directory only after confirming its ACLs and paths. Start the CA and run `step ca health` against both `https://localhost:<port>` and the configured CA URL, validating TLS with the existing root.
2. Issue a short-lived test certificate for an approved SAN using the intended provisioner. Verify its leaf-to-new-intermediate-to-existing-root chain, SAN, key usage, and validity. Confirm an unapproved SAN is still denied. Check the CA logs and Windows service status.
3. From a Windows client, validate the endpoint with the normal Windows trust store. From a rebuilt Docker image, run the documented OpenSSL TLS check in [Development CA client setup](DevelopmentCa-Client-Setup.md). Test a real service consumer and confirm it presents the new leaf certificate.
4. Replace service leaf certificates in a controlled order. Confirm every application reloads the files or is restarted and presents the new chain. The old intermediate may remain necessary to validate still-live leaf certificates; keep it available during the transition where chain delivery requires it.
5. Once all consumers validate the new chain and all old-intermediate leaf certificates have expired or been replaced, archive the old intermediate certificate and its metadata for audit. Securely retire the old intermediate private key according to the organization's key-destruction procedure. Do not revoke it until clients' revocation behavior and consequences are understood.

### Rollback

If health checks, test issuance, chain validation, or a consumer check fails, stop the replacement service. Restore the preserved old data directory and service paths, start the old CA, and confirm both health URLs and a test leaf chain to the existing root. Keep any leaf certificates issued by the replacement intermediate out of production; replace them with certificates from the restored CA. Since the root did not change, clients do not need trust-store rollback. Record the failure and do not destroy either intermediate key until the cause is understood.

## Root rollover (new trust anchor)

A root rollover changes what clients trust and requires a coordinated trust-store rollout. Do this as a separate change from an intermediate rollover unless a root compromise requires an incident response. Root rotation is not performed by `step ca renew` and is not supported by the repository setup script as an in-place operation.

### Prepare the new root and client overlap

1. Inventory every Windows host, WSL/Linux distribution, Docker base image, application image, and service certificate issuer that consumes the current CA. Identify owners and a way to confirm each has installed the new root. Schedule enough overlap time for image rebuilds and redeployments.
2. Create a new root key and self-signed root certificate in a controlled offline ceremony, preferably on new protected offline media. Create two verified, separately stored key backups; record certificate fingerprint, validity, algorithm, and key backup hashes. Keep the new root key offline after signing the new intermediate. Do not overwrite the current root or its media.
3. Create and sign a new intermediate from the new root. Prepare a separate CA configuration/data directory and service deployment for the new hierarchy. Preserve SAN policy, provisioners, certificate lifetimes, and a tested issuance path. Use a parallel CA endpoint/port during staging if possible; changing the existing endpoint before client trust is ready risks an outage.
4. Publish the new **public** root certificate and its fingerprint through an authenticated, independently verifiable channel. A fingerprint copied alongside the certificate from the same untrusted location is not independent verification.
5. Add the new root alongside the old root in Windows machine trust stores and Linux/WSL trust stores using the platform's approved process. Build a new Docker base image containing both public roots with the existing verified-root procedure adapted and reviewed for two roots. Rebuild and redeploy application images. Confirm old-root trust still works and the new root fingerprint matches the separately recorded value.

### Cut over and complete migration

1. Start the new CA and verify its HTTPS health endpoint, TLS identity, approved and denied SAN issuance, and a test leaf chain to the new root. Confirm its intermediate key is online only on the CA host and root key media is disconnected.
2. Issue new leaf certificates from the new CA and deploy them to a canary service. Validate from Windows and from the rebuilt container image. Expand deployment after successful checks.
3. Switch remaining services to new-chain certificates. Verify actual presented certificates and chain validation from every supported client platform. Check issuance and renewal jobs point at the intended CA and trust fingerprint. Keep both roots installed throughout this migration.
4. Keep the old CA available only as needed to support existing old-chain certificates and recovery. Once every old-chain leaf has expired or been replaced, and monitoring confirms no old chain is in use, remove the old root from Windows/Linux trust and build a final Docker image without it. Roll out that image and verify applications still connect. Archive public certificate/fingerprint records; retire the old root key under the approved offline-media destruction process only after the rollback period closes.

### Rollback

If the new CA, client trust rollout, or canary validation fails, stop new issuance from the new CA and route issuance back to the old CA. Keep both roots trusted while any new-root leaf is deployed. Replace those leaves with old-chain leaves and verify the old CA endpoint and consumers. Remove the new root from clients only after no deployed certificate chains to it. Do not delete the new CA data or destroy its root-key media until the incident is understood and rollback is complete.

## Outage and compromise decisions

- **CA unavailable during a planned rollover:** pause cutover, leave the old CA and current client trust unchanged, and restore service using the recovery runbook. Do not begin root removal or retire old keys. For short-lived leaf certificates, monitor expiry and prioritize restoring issuance before certificates expire.
- **CA unavailable after cutover:** use the documented online-state recovery process for that CA generation. Do not restore an old-generation backup over a newer CA without explicitly deciding which issued certificates and database state will be lost.
- **Intermediate suspected compromised:** stop issuance and isolate the CA; create a replacement intermediate and replace affected leaves promptly. Treat existing leaves as potentially usable until all relying parties have demonstrably stopped trusting them; this deployment does not establish reliable revocation enforcement.
- **Root suspected compromised:** treat the entire hierarchy as untrusted. Build a new root/intermediate hierarchy, distribute the new root through a verified out-of-band process, replace all leaf certificates, and remove the compromised root from trust stores after migration. Root compromise cannot be repaired by merely replacing the intermediate.
- **Both offline root-key copies unavailable:** do not claim a normal rotation can be performed. Preserve the online CA state and public certificates for investigation; establish a new hierarchy and migrate clients as a root rollover, documenting that old-chain trust cannot be extended or re-signed.

## Evidence to record

For each rehearsal and live change, retain the change window, operator, tool versions, before/after root and intermediate fingerprints, backup manifest verification, configuration diff, health-check results, test certificate chain/SAN/expiry, Windows and Docker validation results, consumer rollout status, rollback decision, and key-media custody/destruction record. Never include private keys, passphrases, or unredacted secret files in the evidence.
