# AGENTS.md

Notes for coding agents. The first part covers running an install script built with this gem; the second covers changing the gem. People should start with [README.md](./README.md).

## Running an install script

An install script (`install.rb`) uses this gem's DSL. It creates real AWS resources that cost money, so:

- Run `plan` first and show the person what it reports. Run `install` only when they've asked for it.
- Never pass AWS keys on the command line. Use the person's AWS profile or SSO session (`AWS_PROFILE=...`). If credentials are missing or expired, the run exits 3 and says which command to run (for example `aws sso login --profile prod`); ask the person to run it.
- `.installer_config.json` holds generated passwords and tokens. Don't print it, paste it or commit it.

### Commands and flags

```sh
ruby install.rb plan --yes --json           # what would change; changes nothing
ruby install.rb status --yes --json         # the same checks, to see what exists
ruby install.rb install --yes --json        # set everything up (also: apply, or no command)
ruby install.rb --help                      # every flag and setting
```

- `--yes` (or `--non-interactive`, or `CONVOX_INSTALLER_NON_INTERACTIVE=1`): never prompt. Always pass it: without a terminal and without `--yes`, the run stops before changing anything (exit 2, `missing: ["confirmation"]`).
- `--json` (or `CONVOX_INSTALLER_JSON=1`): JSON events on stdout, one per line. Human logs, and all output from `convox`, `terraform` and the script itself, go to stderr.
- Settings: `--stack-name prod`, `--set key=value`, `CONVOX_INSTALLER_<KEY>=value`, the config file (`--config FILE`, default `./.installer_config.json`). Flags win over environment variables, which win over the file. Prompt keys also read bare names (`STACK_NAME`). Pass secrets as environment variables rather than flags, so they stay out of the process list.

### Exit codes

| Code | Type | What to do |
| --- | --- | --- |
| 0 | | Done. For `plan` and `status`, read `changes_pending` and `pending`. |
| 1 | `unexpected_error` | A bug in the gem or the script. Report it with the stderr output. |
| 2 | `missing_input`, `usage` | Supply the settings in `error.missing` or fix `error.invalid`, then run the same command again. |
| 3 | `precondition_failed` | Fix the environment (install a tool, sign in to AWS, use the right account), then run again. |
| 4 | `step_failed` | A command failed in `error.step`. Read stderr, fix the cause, run the same command again. |
| 5 | `cancelled` | The input ended at a prompt. Use `--yes`. |
| 130 | `interrupted` | Interrupted. Run the same command again to resume. |

### JSON events

Every event has `event` and `time` (UTC, ISO 8601). Secrets are replaced with `[hidden]` in every event and log line.

- `start`: `version` (gem), `command` (`install`, `plan` or `status`), `dry_run` (true for `plan` and `status`).
- `config`: `file`, `settings` (visible settings, secrets hidden) and `sources` (where each came from: `flag`, `env:<NAME>`, `file`, `default`, `generated`, `prompt`).
- `step`: `step` (a stable name), `status`, and `description`. Statuses:
  - `started`: the step began (install only).
  - `done`: it made its change, or a check passed.
  - `skipped`: nothing to do; `state` is `present` and `reason` says why.
  - `pending`: in `plan` and `status`, the step would make a change. `action` (`create`, `update`, `resume`, `apply`, `run`, `check`), `state` (`missing`, `outdated`, `incomplete`, `unknown`) and an optional `reason`.
  - `failed`: `error` with `type`, `message`, `next_step`.
  - Some steps add fields: `rack_dir`, `command`, `files` (Terraform files that would change), `resources` (each address `present` or `missing`), `keys` (environment variable names that changed), `version`, `file`.
- `would_run`: in `plan` and `status`, a `convox` command the script would run (`command`, secrets masked).
- `result`: always the last event. `command`, `status` (`succeeded`, `failed`, `cancelled`), `exit_code`, `steps` (each `step`, `status`, `action`, `state`), `outputs` (values the script added with `result_output`), `config_file`, and on failure `error` (`type`, `message`, `step`, `next_step`, plus `missing` and `invalid` for input errors). `plan` and `status` add `pending` (step names), `changes_pending`, and `stopped_early` (`reason`) when a later step needs a resource that doesn't exist yet.

### Resuming

Every step checks the current state first, so after a failure, fix the cause and run the same command again: finished steps report `skipped`. An interrupted `convox rack install` is resumed with `terraform init` and then `terraform apply` in the rack directory. Generated names and passwords are saved to the config file as soon as they're made, so a re-run reuses them. If the config file is lost, a re-run generates new ones and tries to create new resources, so keep it.

### Steps

`requirements`, `config`, `convox_rack`, `convox_current_rack`, `convox_rack_api`, `convox_app`, `convox_app_directory`, `docker_registry`, `terraform_s3_bucket`, `terraform_rds_database`, `terraform_elasticache`, `terraform_apply`, `convox_env`, then any custom steps the script defines. The `terraform_*` steps that write files are skipped when the file on disk already matches; `terraform_apply` is skipped when `terraform plan` finds no changes. `requirements`, `config` and `convox_rack_api` are checks and report `done` on every run.

## Changing the gem

```sh
bundle install
bundle exec rspec      # must pass; no network
bundle exec rubocop    # must be clean
```

CI (`.github/workflows/ci.yml`) runs both on Ruby 3.2, 3.3 and 3.4. Gemfile.lock isn't committed (it's a gem, and the newest RuboCop dependencies need a newer Ruby than 3.2).

### Layout

- `lib/convox_installer.rb`: the DSL that scripts `include`. It parses the command line on first use, sets up the context and prints the result at exit (`at_exit` calls `Runner#finish`, then exits with its code).
- `lib/convox_installer/`:
  - `options.rb` (command line), `settings.rb` (the gem's own settings: drives `--help`, flags and env names), `config.rb` (loading, prompting, validating and saving settings).
  - `runner.rb` (named steps and the result), `reporter.rb` (JSON events and the logger), `errors.rb` (error classes and exit codes).
  - `shell.rb` (every subprocess goes through `Shell`), `masker.rb` (hides secrets in logs and events), `aws_session.rb` (credential chain, `sts get-caller-identity`, exported credentials), `requirements.rb` (tool checks), `platform.rb` (OS, Convox config directory, install hints), `context.rb` (holds them together).
- `lib/convox/client.rb`: the steps that touch Convox, Terraform and AWS.
- `terraform/*.tf.erb`: templates written into the rack directory. `s(:key)` renders an escaped HCL string, `v(:key)` a raw value.
- `spec/`: unit specs use `FakeExecutor` (`spec/support/fake_executor.rb`) to answer commands. `spec/lib/convox_installer_spec.rb` runs `examples/full_installation.rb` as a real process with fake `convox`, `aws` and `terraform` executables (`spec/fixtures/fake_tools.rb`).

### Rules

- **No real commands or network in specs.** `spec_helper.rb` installs `RefusingExecutor`, which raises on any command not stubbed, and WebMock blocks HTTP. Never run `convox rack install`, `terraform apply` or any AWS command while developing.
- **Every subprocess goes through `context.shell`** (`capture` or `stream`), with an argv array. Pass secrets on stdin or in the environment, never as arguments; when that can't be avoided, register them with `context.masker.add`.
- **Steps check before they change.** Inside `runner.step`, look at the current state, call `step.skip!(reason)` when there's nothing to do, and call `step.plan!(action:)` immediately before the first change. In `plan` and `status`, `plan!` ends the step as pending; code after it must be the only code that changes anything. Step names are part of the interface: don't rename them.
- **Errors say what to do next.** Raise `MissingInput`, `PreconditionFailed` or `StepFailed` with a `next_step:`. Anything else becomes exit code 1.
- **Templates must stay compatible with existing installs.** Resource addresses (`aws_db_instance.rds_database`, `aws_s3_bucket.docs_s3_bucket`, `aws_iam_access_key.docspring_user_access_key` and the rest) and names are in real Terraform state; changing one makes Terraform destroy and recreate the resource. Defaults for an existing resource come from its state (`resource_attributes`), and new defaults apply only to new resources. Don't add a `required_providers` block: Convox pins the AWS provider (5.100.0 in Convox 3.26.0), and `convox rack update` and `uninstall` run `terraform init -upgrade`.
- **New settings** go in `Settings::KNOWN` with a title and description, and in the README's settings table. Bare environment names are read only for a script's prompt keys.

### Convox facts the code relies on

Checked against the Convox source at tag 3.26.0 (`pkg/cli/rack.go`, `pkg/rack/terraform.go`, `vendor/github.com/convox/stdcli`):

- `convox rack install aws <name> [key=value ...]` takes `--version` and writes the rack's Terraform config to `<config dir>/racks/<name>/` (`main.tf`, `vars.json`, local `terraform.tfstate` unless `CONVOX_TERRAFORM_BACKEND` is set). It fails with "rack name in use" if that directory exists.
- The config directory is `$CONVOX_CONFIG`, otherwise `~/Library/Preferences/convox` on macOS and `$XDG_CONFIG_HOME/convox` (`~/.config/convox`) on Linux. `convox switch <rack>` writes `current` there.
- For AWS, the CLI requires `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in the environment and runs a binary named `terraform` (no OpenTofu option; the gem puts a `terraform` symlink to `tofu` first on `PATH`).
- The rack's Terraform outputs include `api` (the rack API URL with credentials, sensitive); `module.system.cluster` has `vpc` and `subnets`.
- Rack names match `^[a-z][a-z0-9-]*$`, at most 26 characters.
- Most commands have no JSON output; `convox api get <path>` returns the API's JSON. `convox env` prints `KEY=value` lines, and `convox env set` reads `KEY=value` lines from stdin when stdin isn't a terminal.
