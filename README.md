# groceries_features

Black box feature specs for [Groceries](https://github.com/cbrenner04/Groceries).

## Local development

Install the bundled gems and Chrome. Create a local config/env.yml using config/env.yml.example.
Set the development database URL and frontend host. Run against your local Groceries instance with:

    rspec

Set HEADLESS=true to run Chrome headlessly. Feature results reporting is optional. To enable it,
run the local groceries_features_results app and configure RESULTS_URL, RESULTS_USER and RESULTS_PASSWORD.

## Disposable AWS staging

Service integration details live in [docs/aws-staging-integration.md](docs/aws-staging-integration.md).
Update that contract when groceries-service staging workflows or artifacts change.

Install and authenticate the GitHub and AWS CLIs. Install OpenSSH, curl and dig.

- GitHub access to cbrenner04/groceries-service requires Actions read and artifact download access.
- SSH: use [Manage AWS staging](https://github.com/cbrenner04/groceries-service/actions/workflows/manage-staging.yml)
  with action **authorize**, the retained **run_id**, and your public IPv4 before the first test run from a new network.
  Optional: set `AWS_STAGING_AUTO_AUTHORIZE=1` so the helper dispatches **authorize** for you (requires Actions write on the
  service repository).
- The AWS CLI session must use the disposable staging account. It needs lightsail:GetInstances
  in us-east-1, plus lightsail:GetInstance and lightsail:GetInstanceAccessDetails on the disposable
  staging instances. The GitHub workflow applies the SSH firewall change with its staging role.
- Run [Run AWS staging](https://github.com/cbrenner04/groceries-service/actions/workflows/run-staging.yml)
  on the default branch with interactive retention enabled. Wait for it to succeed. If no deployment
  is active or the current one has expired, start a retained run and wait for readiness.

Run the suite or use ordinary RSpec selection:

    ENV=staging rspec
    ENV=staging rspec spec/features/lists/lists_spec.rb:496
    ENV=staging rspec spec/features/lists/lists_spec.rb --example 'is shared with a new user'
    HEADLESS=true ENV=staging PARALLELS=2 bash run_tests.sh

The helper resolves the retained run and its frontend, opens SSH when your IPv4 is already authorized,
and connects to the run-specific database through a private SSH tunnel. Parallel workers and their
cleanup share the parent tunnel. Keep the run ID, service commit and release SHA-256 from the console
output as test evidence.

To release the host early, open
[Manage AWS staging](https://github.com/cbrenner04/groceries-service/actions/workflows/manage-staging.yml)
on the default branch. Choose stop and supply the exact run ID and attempt from the retained deployment.
Leave the operator IPv4 blank.
