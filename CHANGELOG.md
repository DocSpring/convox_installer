# Changelog

## 4.0.1

- Running the install again after `convox rack install` failed during `terraform init` (a registry error part of the way through) now finishes the install. The rack directory was left with some providers missing, and the resume ran `terraform apply` without `init`, which failed with "required by this configuration but no version is selected". Resuming now always runs `terraform init` first.

## 4.0.0

4.0.0 brings the gem up to date with the current Convox v3 CLI, Terraform or OpenTofu, the AWS provider and Ruby. It also adds a non-interactive mode for CI and coding agents. Scripts written for 3.x keep working with a few changes (see "Upgrading a 3.x script" below).

### Breaking changes

- **Ruby 3.2 or later.** The gem no longer depends on ActiveSupport, HTTParty, `os` or `json`. If your script used ActiveSupport methods (`present?`, `symbolize_keys`, `1.day`) because the gem loaded it, require ActiveSupport yourself or replace those calls.
- **AWS credentials come from the standard AWS credential chain** (`AWS_PROFILE`, SSO, environment variables, instance roles). The installer no longer prompts for an access key, and `Config::DEFAULT_PROMPTS` no longer has `aws_access_key_id` or `aws_secret_access_key`. `config.fetch(:aws_access_key_id)` raises `KeyError` on a new install. Use `aws_env` (an environment hash for your own `aws` commands) and `aws_identity` (account and principal) instead. Explicit keys in `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` still work. Keys saved in a 3.x config file are kept and used.
- **The installer checks the AWS account.** It shows the account and principal from `aws sts get-caller-identity` in the summary, saves the account ID to the config file, and stops if a later run uses credentials for a different account.
- **Convox v2 support is gone.** The gem needs the Convox v3 CLI. The last version for Convox v2 is 1.0.9.
- **Terraform 1.6 or later, or OpenTofu.** Set `terraform_binary` to `tofu` to use OpenTofu; the installer uses `tofu` on its own when `terraform` isn't installed. The AWS CLI must be v2.9 or later.
- **New Terraform resources:**
  - The S3 bucket uses the separate resources the AWS provider now expects: versioning, KMS encryption (now with a bucket key), a public access block, ownership controls (new buckets) and CORS. The deprecated inline `acl`, `cors_rule` and encryption blocks are gone. Versioning is on for new buckets, with old versions expiring after 30 days. Existing buckets keep their versioning setting.
  - New RDS databases use Postgres 17, gp3 storage, encryption, 7 days of backups and deletion protection. Existing databases keep their engine version (read from AWS, so Terraform doesn't plan a downgrade), storage type and encryption. Changing `database_storage_encrypted` on an existing database is refused, since it would replace the database.
  - New installs get an ElastiCache replication group with TLS, encryption at rest and an AUTH token, so `elasticache_details[:redis_url]` starts with `rediss://`. Your app's Redis client must support TLS. Installs that already have the 3.x `aws_elasticache_cluster` keep it unchanged (or set `elasticache_legacy_cluster`).
  - `convox_installer.tf` now holds the `provider "aws"` block and a data source for the rack's VPC. The installer stops with instructions if an older file in the rack directory still configures the provider.
- **`apply_terraform_update!` runs `terraform plan` and applies that saved plan**, instead of `terraform apply -auto-approve`. It skips the apply when the plan has no changes. The installer reads the rack's state with `terraform state pull` instead of the local `terraform.tfstate` file, so remote backends work.
- **Environment variables:** every setting reads `CONVOX_INSTALLER_<KEY>` first. Bare names (`STACK_NAME`) still work for the keys in your script's prompts, as in 3.x. The gem's own optional settings (`database_instance_class` and the rest) read only the prefixed name, so a `DATABASE_PASSWORD` in your shell for another project isn't picked up.
- **Output and exit codes:** each step prints `==> <step>: <description>`, and the script ends with a summary and an exit code that says how it went (see the README). Errors from the gem no longer print a Ruby backtrace. `run_convox_command!` prints the command with secrets masked.
- `backup_convox_host_and_rack` does nothing when the rack is already installed, so a re-run keeps your current rack.
- The config file (`.installer_config.json`) is written with mode 0600 and records the gem version. AWS credentials passed in the environment or on the command line are not saved to it.

### New

- **Commands:** `install` (the default, also called `apply`), `plan` (shows which steps would change something, and changes nothing) and `status` (the same checks, to see what exists).
- **Non-interactive mode:** `--yes` (or `--non-interactive`, or `CONVOX_INSTALLER_NON_INTERACTIVE=1`) never prompts. A run with missing settings exits with code 2 and lists them. A run without a terminal and without `--yes` stops before it changes anything and asks for `--yes`.
- **Settings from anywhere:** flags (`--stack-name prod`, `--set key=value`), environment variables, a config file (`--config FILE`), then defaults.
- **`--json`:** one JSON event per line on stdout (`start`, `config`, `step`, `would_run`, `result`), with human logs on stderr. Secrets are masked in every event and log line.
- **Named, resumable steps.** Each step checks the current state first and is skipped when it's done, so a failed run can be repeated. Custom steps in your script: `step 'name', 'description', check: -> { ... } do ... end`.
- `set_convox_env!(values, promote: false)` sets only the app environment variables that changed, sending values on stdin rather than the command line. `convox_env_vars`, `convox_processes` and `convox_api_get(path)` read the app's state.
- `capture_convox_command!(cmd)` runs a `convox` command and returns its output, such as the release ID from `convox build --id`.
- `result_output(key, value)` adds a value to the final result.
- Resuming an interrupted `convox rack install`: if the rack directory exists without an API endpoint, the installer runs `terraform apply` in it.
- Linux support, with install hints for macOS and Linux.
- Rack options: `convox_rack_version`, `convox_rack_params`, `convox_proxy_protocol`, `availability_zones`.

### Upgrading a 3.x script

1. Change the gem version to `'~> 4.0'` and run with Ruby 3.2 or later.
2. Remove anything that reads `config.fetch(:aws_access_key_id)` or `:aws_secret_access_key`. For your own `aws` commands, pass `aws_env` as the environment: `system(aws_env, 'aws', 's3', 'rm', ...)`.
3. Replace backtick calls such as `` `convox env --rack ...` `` and `` `convox ps --rack ...` `` with `convox_env_vars` and `convox_processes`. They use the same credentials as the installer and raise a clear error when they fail.
4. Replace `run_convox_command! "env set #{...}"` with `set_convox_env!(desired_env)`. It compares with the current values, sets only what changed and keeps the values off the command line.
5. Wrap your own changes in `step` blocks with a `check:`, so re-runs and `plan` report them properly.
6. If your app connects to Redis, make sure it accepts `rediss://` URLs for new installs.

Existing installs keep their resources: the installer reads the Terraform state and keeps the current database version, storage, bucket versioning and the 3.x Redis cluster. Run `ruby install.rb plan` first to see what would change.

## 3.2.1 and earlier

See the [git history](https://github.com/DocSpring/convox_installer/commits/master).
