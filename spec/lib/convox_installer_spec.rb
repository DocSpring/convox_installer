# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'rbconfig'

# Runs examples/full_installation.rb as a real script, with fake convox, aws and terraform
# commands first on PATH (spec/fixtures/fake_tools.rb). Nothing reaches AWS or Convox.
RSpec.describe ConvoxInstaller do
  let(:root) { Dir.mktmpdir('installer-e2e-') }
  let(:bin_dir) { File.join(root, 'bin') }
  let(:work_dir) { File.join(root, 'work') }
  let(:state_dir) { File.join(root, 'state') }
  let(:convox_dir) { File.join(root, 'convox') }
  let(:script) { File.expand_path('../../examples/full_installation.rb', __dir__) }
  let(:fake_tools) { File.expand_path('../fixtures/fake_tools.rb', __dir__) }
  let(:registry_env) do
    { 'DOCKER_REGISTRY_USERNAME' => 'registry-user', 'DOCKER_REGISTRY_PASSWORD' => 'registry-password-value' }
  end

  before do
    [bin_dir, work_dir, state_dir, convox_dir].each { |dir| FileUtils.mkdir_p(dir) }
    %w[convox aws terraform].each do |tool|
      path = File.join(bin_dir, tool)
      File.write(path, <<~SH)
        #!/bin/sh
        RUBYOPT= exec "#{RbConfig.ruby}" --disable-gems "#{fake_tools}" #{tool} "$@"
      SH
      File.chmod(0o755, path)
    end
  end

  after { FileUtils.rm_rf(root) }

  # Clears anything from the developer's environment that the installer would read.
  def clean_env
    names = ENV.keys.select { |name| name.start_with?('AWS_', 'CONVOX_') }
    names += ConvoxInstaller::Settings::KNOWN.keys.flat_map { |key| ConvoxInstaller::Settings.env_names(key) }
    names += %w[STACK_NAME INSTANCE_TYPE RANDOM_ID ADMIN_EMAIL ADMIN_PASSWORD SECRET_KEY_BASE
                AUTOSTART_CONVOX_INSTALLATION]
    names.uniq.to_h { |name| [name, nil] }
  end

  def run_script(*args, env: registry_env)
    full_env = clean_env.merge(
      'PATH' => "#{bin_dir}:#{ENV.fetch('PATH')}",
      'CONVOX_CONFIG' => convox_dir,
      'FAKE_STATE_DIR' => state_dir,
      'AWS_PROFILE' => 'agent-profile'
    ).merge(env)
    stdout, stderr, status = Open3.capture3(full_env, RbConfig.ruby, script, *args, chdir: work_dir, stdin_data: '')
    events = stdout.lines.map { |line| JSON.parse(line) }
    { events: events, stderr: stderr, stdout: stdout, exit_code: status.exitstatus,
      result: events.find { |e| e['event'] == 'result' } }
  end

  def step_statuses(run)
    run[:result]['steps'].to_h { |s| [s['step'], s['status']] }
  end

  def calls
    File.readlines(File.join(state_dir, 'calls.log')).map { |line| JSON.parse(line) }
  end

  def fake_state
    JSON.parse(File.read(File.join(state_dir, 'state.json')))
  end

  it 'installs everything, then finds nothing to do on the next run' do
    run = run_script('--yes', '--json')
    expect(run[:exit_code]).to eq(0), run[:stderr]
    expect(run[:result]).to include('command' => 'install', 'status' => 'succeeded', 'exit_code' => 0,
                                    'outputs' => { 'domain' => 'web.example-app.fake123.convox.cloud' })
    expect(step_statuses(run)).to eq(
      'requirements' => 'done', 'config' => 'done', 'convox_rack' => 'done', 'convox_current_rack' => 'done',
      'convox_rack_api' => 'done', 'convox_app' => 'done', 'convox_app_directory' => 'done',
      'docker_registry' => 'done', 'terraform_s3_bucket' => 'done', 'terraform_rds_database' => 'done',
      'terraform_elasticache' => 'done', 'terraform_apply' => 'done', 'convox_env' => 'done',
      'initial_deploy' => 'done', 'database_setup' => 'done'
    )
    expect(run[:events].first).to include('event' => 'start', 'command' => 'install', 'version' => ConvoxInstaller::VERSION)

    # Every line on stdout is an event; the human log went to stderr.
    expect(run[:events].map { |e| e['event'] }.uniq).to match_array %w[start step config result]
    expect(run[:stderr]).to include '==> convox_rack: Install the Convox rack convox'

    # Secrets never reach the output.
    output = run[:stdout] + run[:stderr]
    %w[registry-password-value fake-exported-secret fake-session-token fake-app-secret fake-api-pw].each do |secret|
      expect(output).not_to include(secret)
    end
    expect(output).not_to include(fake_state['env']['DATABASE_URL'][%r{:([^:@/]+)@}, 1])

    # convox and terraform got the credentials resolved from the AWS profile.
    convox_calls = calls.select do |c|
      %w[convox terraform].include?(c['tool']) && !%w[--version version].include?(c['argv'].first)
    end
    expect(convox_calls.map { |c| c['aws_key'] }.uniq).to eq ['ASIAFAKE']
    install = calls.find { |c| c['argv'].first(2) == %w[rack install] }
    expect(install['argv']).to include('aws', 'convox', 'node_type=t3.medium', 'region=us-east-1',
                                       'proxy_protocol=true')

    expect(fake_state['env']).to include('REDIS_URL' => start_with('rediss://:'),
                                         'AWS_S3_BUCKET' => start_with('convox-app-uploads-'),
                                         'DOMAIN_NAME' => 'web.example-app.fake123.convox.cloud')
    expect(fake_state['ran']).to eq ['web rake db:prepare --rack convox']
    expect(File.read(File.join(work_dir, '.convox', 'app'))).to eq "example-app\n"
    saved = JSON.parse(File.read(File.join(work_dir, '.installer_config.json')))['config']
    expect(saved).to include('aws_account_id' => '123456789012', 'database_setup_done' => 'true')
    expect(saved.keys).not_to include('aws_access_key_id', 'aws_secret_access_key')

    rerun = run_script('--yes', '--json')
    expect(rerun[:exit_code]).to eq(0), rerun[:stderr]
    # The checks report done; every other step finds nothing to do.
    statuses = step_statuses(rerun).except('requirements', 'config', 'convox_rack_api')
    expect(statuses.values.uniq).to eq(['skipped']), statuses.inspect

    plan = run_script('plan', '--json')
    expect(plan[:exit_code]).to eq(0), plan[:stderr]
    expect(plan[:result]).to include('command' => 'plan', 'changes_pending' => false, 'pending' => [])
  end

  it 'plans a new install without changing anything' do
    plan = run_script('plan', '--json')
    expect(plan[:exit_code]).to eq(0), plan[:stderr]
    expect(plan[:result]).to include('status' => 'succeeded', 'changes_pending' => true)
    expect(plan[:result]['pending']).to include('convox_rack', 'convox_app', 'terraform_apply')
    expect(calls.map { |c| c['argv'].first(2) }).not_to include(%w[rack install], %w[apps create])
    expect(Dir.exist?(File.join(convox_dir, 'racks'))).to be false
  end

  it 'lists the missing settings and exits 2 in a non-interactive run' do
    run = run_script('--yes', '--json', env: {})
    expect(run[:exit_code]).to eq 2
    expect(run[:result]).to include('status' => 'failed', 'exit_code' => 2)
    expect(run[:result]['error']).to include('type' => 'missing_input',
                                             'missing' => %w[docker_registry_username docker_registry_password])
    expect(run[:result]['error']['next_step']).to include '--docker-registry-username VALUE'
    expect(calls.map { |c| c['argv'].first(2) }).not_to include(%w[rack install])
  end

  it 'asks for --yes instead of prompting when stdin is not a terminal' do
    run = run_script('--json')
    expect(run[:exit_code]).to eq 2
    expect(run[:result]['error']).to include('missing' => ['confirmation'])
    expect(run[:stderr]).to include 'Next: Check the settings above, then run the same command with --yes.'
  end

  it 'explains a bad flag' do
    run = run_script('--json', '--no-such-flag')
    expect(run[:exit_code]).to eq 2
    expect(run[:result]).to include('status' => 'failed', 'error' => include('type' => 'usage'))
  end
end
