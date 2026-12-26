# AWS disposable staging integration contract

`spec/support/aws_staging.rb` may depend only on the items below. When
`groceries-service` changes any of them, update this repository in the same change
batch (or immediately after).

## Service repository

| Item | Value |
| --- | --- |
| GitHub repository | `cbrenner04/groceries-service` |
| Default branch | Whatever `gh api …/repos/{repo}` reports as `default_branch` |

## DNS and browser targets

| Item | Value |
| --- | --- |
| Staging API hostname | `api-staging.groceries-app.com` |
| Resolved record | Exactly one public IPv4 `A` record (no `AAAA`, no `CNAME` ambiguity) |
| Staging frontend (Capybara) | `https://staging.groceries-app.com` |

## GitHub Actions workflows

| Workflow file | Purpose |
| --- | --- |
| `.github/workflows/run-staging.yml` | Provisions the retained disposable host |
| `.github/workflows/manage-staging.yml` | `authorize` (SSH /32) or `stop` (early teardown) |

Provisioning attempt requirements for local tests:

- `workflow_dispatch` on the service default branch
- `status` `completed`, `conclusion` `success`
- Path `.github/workflows/run-staging.yml`

## Connection artifact

| Item | Value |
| --- | --- |
| Name | `staging-connection-{run_id}` |
| File inside artifact | `staging-connection.json` |
| `run_id` format | `{github_run_id}-{github_run_attempt}` (digits and hyphen only) |

### `staging-connection.json` fields

| Field | Expected shape |
| --- | --- |
| `run_id` | Matches the artifact name and Lightsail tags |
| `ipv4` | Public IPv4; must match current `api-staging` DNS |
| `expiry` | UTC ISO 8601; must match `groceries-expires-at` tag |
| `ssh_host_key` | `ssh-ed25519` public key (enrolled pin) |
| `api_url` | `https://api-staging.groceries-app.com` |
| `frontend_url` | `https://staging.groceries-app.com` |
| `service_commit` | 40-character lowercase git SHA |
| `release_sha256` | 64-character lowercase hex digest |
| `release_artifact_id` | Non-empty numeric GitHub artifact id (opaque; format validated only) |

## Lightsail host

| Item | Value |
| --- | --- |
| Instance name | `groceries-staging-{run_id}` |
| Region | `us-east-1` |
| Environment tag | `groceries-environment` = `disposable-staging` |
| Run tag | `groceries-run-id` = `{run_id}` |
| Expiry tag | `groceries-expires-at` = same as connection `expiry` |
| Attachments | No static IP; system disks only |
| Public PostgreSQL | Port 5432 must not appear on the public firewall |

## Database

| Item | Value |
| --- | --- |
| Run-specific database name | `groceries_staging_{run_id}` with hyphens replaced by underscores |
| Application role | `groceries` |
| Listener | PostgreSQL on loopback only (verified over SSH during tunnel setup) |

## Local operator actions

SSH firewall changes are performed by **Manage AWS staging** in the service repo, not
by local AWS write permissions. Optional automation: set `AWS_STAGING_AUTO_AUTHORIZE=1`
to dispatch `authorize` from the helper (requires GitHub Actions write on the service
repository).