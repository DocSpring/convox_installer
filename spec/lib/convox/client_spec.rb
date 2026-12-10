# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Convox::Client do
  include FakeRack

  let(:executor) { FakeExecutor.new }
  let(:command) { :install }
  let(:context) do
    build_context(command: command, executor: executor).tap { |c| c.terraform_binary = '/usr/bin/terraform' }
  end
  let(:settings) do
    {
      stack_name: 'test-rack',
      aws_region: 'us-west-2',
      instance_type: 't3.large',
      random_id: 'ab12cd34',
      convox_app_name: 'myapp'
    }
  end
  let(:config) { settings.dup }
  let(:client) { described_class.new(context: context, config: config) }

  around do |example|
    with_convox_config_dir { example.run }
  end

  before do
    stub_aws(executor)
    stub_terraform_reads(executor)
  end

  def step_events
    events(context).select { |e| e['event'] == 'step' && e['status'] != 'started' }
  end

  describe 'Convox CLI version' do
    {
      '3.26.0' => true,
      '3.0.0' => true,
      '3.25.14rc2' => true,
      '20210208170413' => false,
      '4.0.0' => false
    }.each do |version, expected|
      it "#{expected ? 'accepts' : 'rejects'} #{version}" do
        executor.on('convox', '--version') { "#{version}\n" }
        expect(client.convox_3_cli?).to be expected
      end
    end

    it 'parses the version' do
      executor.on('convox', '--version') { "3.26.0\n" }
      expect(client.cli_version).to eq Gem::Version.new('3.26.0')
    end
  end

  describe '#rack_dir' do
    it 'is under CONVOX_CONFIG' do
      expect(client.rack_dir).to eq File.join(ENV.fetch('CONVOX_CONFIG'), 'racks', 'test-rack')
    end
  end

  describe '#backup_convox_host_and_rack' do
    it 'moves the current rack setting aside' do
      current = File.join(ENV.fetch('CONVOX_CONFIG'), 'current')
      File.write(current, '{"name":"other","type":"terraform"}')
      client.backup_convox_host_and_rack
      expect(File.exist?(current)).to be false
      expect(File.read("#{current}.bak")).to include 'other'
    end

    it 'keeps the current rack setting when the rack is already installed' do
      current = File.join(ENV.fetch('CONVOX_CONFIG'), 'current')
      File.write(current, '{"name":"test-rack","type":"terraform"}')
      create_rack_dir('test-rack')
      @tf_outputs = installed_outputs
      client.backup_convox_host_and_rack
      expect(File.exist?(current)).to be true
    end

    context 'when planning' do
      let(:command) { :plan }

      it 'changes nothing' do
        current = File.join(ENV.fetch('CONVOX_CONFIG'), 'current')
        File.write(current, '{}')
        client.backup_convox_host_and_rack
        expect(File.exist?(current)).to be true
      end
    end
  end

  describe '#install_convox' do
    it 'requires the region and stack name' do
      expect { described_class.new(context: context, config: {}).install_convox }
        .to raise_error(ConvoxInstaller::MissingInput, 'aws_region, stack_name are missing from the config!')
    end

    it 'runs convox rack install with the AWS credentials from the credential chain' do
      executor.on('convox', 'rack', 'install') do
        create_rack_dir('test-rack')
        @tf_outputs = installed_outputs
        "Installing...\n"
      end

      expect(client.install_convox).to be true

      install = executor.calls_matching('convox', 'rack', 'install').first
      expect(install.argv).to eq %w[
        convox rack install aws test-rack node_type=t3.large region=us-west-2 proxy_protocol=true
      ]
      expect(install.env).to include(
        'AWS_ACCESS_KEY_ID' => 'ASIAEXAMPLE',
        'AWS_SECRET_ACCESS_KEY' => 'exported-secret-key-value',
        'AWS_SESSION_TOKEN' => 'exported-session-token-value',
        'AWS_REGION' => 'us-west-2'
      )
      expect(step_events.last).to include('step' => 'convox_rack', 'status' => 'done')
      expect(human_output(context)).not_to include('exported-secret-key-value')
    end

    it 'leaves out us-east-1c in us-east-1, passes extra parameters and the rack version' do
      config.merge!(aws_region: 'us-east-1', convox_rack_version: '3.26.0', convox_proxy_protocol: 'false',
                    convox_rack_params: 'high_availability=false tags=team=ops,env=prod')
      executor.on('convox', 'rack', 'install') do
        create_rack_dir('test-rack')
        @tf_outputs = installed_outputs
        ''
      end

      client.install_convox

      expect(executor.calls_matching('convox', 'rack', 'install').first.argv).to eq %w[
        convox rack install --version 3.26.0 aws test-rack node_type=t3.large region=us-east-1
        proxy_protocol=false availability_zones=us-east-1a,us-east-1b,us-east-1d,us-east-1e,us-east-1f
        high_availability=false tags=team=ops,env=prod
      ]
    end

    it 'uses explicit access keys from the settings when they are set' do
      config.merge!(aws_access_key_id: 'AKIALEGACY', aws_secret_access_key: 'legacy-secret-value')
      executor.on('convox', 'rack', 'install') do
        create_rack_dir('test-rack')
        @tf_outputs = installed_outputs
        ''
      end

      client.install_convox

      env = executor.calls_matching('convox', 'rack', 'install').first.env
      expect(env).to include('AWS_ACCESS_KEY_ID' => 'AKIALEGACY', 'AWS_SECRET_ACCESS_KEY' => 'legacy-secret-value',
                             'AWS_SESSION_TOKEN' => nil)
      expect(executor.calls_matching('aws', 'configure')).to be_empty
    end

    it 'skips an installed rack' do
      create_rack_dir('test-rack')
      @tf_outputs = installed_outputs

      client.install_convox

      expect(executor.calls_matching('convox', 'rack', 'install')).to be_empty
      expect(step_events.last).to include('step' => 'convox_rack', 'status' => 'skipped', 'state' => 'present')
    end

    it 'resumes an unfinished install with terraform apply in the rack directory' do
      dir = create_rack_dir('test-rack')
      @tf_outputs = {}
      executor.on('/usr/bin/terraform', 'init') { '' }
      executor.on('/usr/bin/terraform', 'apply') do
        @tf_outputs = installed_outputs
        ''
      end

      client.install_convox

      apply = executor.calls_matching('/usr/bin/terraform', 'apply').first
      expect(apply.argv).to eq ['/usr/bin/terraform', 'apply', '-auto-approve', '-input=false', '-no-color']
      expect(apply.chdir).to eq dir
      expect(apply.env).to include('AWS_STS_REGIONAL_ENDPOINTS' => 'regional')
      expect(executor.calls_matching('convox', 'rack', 'install')).to be_empty
    end

    it 'runs terraform init before resuming, even when a failed init left a .terraform directory' do
      dir = create_rack_dir('test-rack') # with a .terraform directory, as a failed init leaves it
      @tf_outputs = {}
      executor.on('/usr/bin/terraform', 'init') { '' }
      executor.on('/usr/bin/terraform', 'apply') do
        @tf_outputs = installed_outputs
        ''
      end

      client.install_convox

      commands = executor.calls_matching('/usr/bin/terraform').map { |call| call.argv[1] } - ['output']
      expect(commands).to eq %w[init apply]
      init = executor.calls_matching('/usr/bin/terraform', 'init').first
      expect(init.argv).to eq ['/usr/bin/terraform', 'init', '-input=false', '-upgrade', '-no-color']
      expect(init.chdir).to eq dir
    end

    it 'fails with exit code 4 and a next step when convox rack install fails' do
      executor.on('convox', 'rack', 'install') { ['', "terraform failed\n", 1] }

      expect { client.install_convox }.to raise_error(ConvoxInstaller::StepFailed) do |error|
        expect(error.exit_code).to eq 4
        expect(error.step).to eq 'convox_rack'
        expect(error.next_step).to include 'Run the same command again'
      end
    end

    it 'refuses a rack directory without main.tf' do
      create_rack_dir('test-rack', main_tf: false)
      expect { client.install_convox }.to raise_error(ConvoxInstaller::PreconditionFailed, /has no main.tf/)
    end

    context 'when planning' do
      let(:command) { :plan }

      it 'reports the install command without running it' do
        client.install_convox

        expect(executor.calls_matching('convox', 'rack', 'install')).to be_empty
        event = step_events.last
        expect(event).to include('step' => 'convox_rack', 'status' => 'pending', 'action' => 'create')
        expect(event['command']).to include 'convox rack install aws test-rack'
      end
    end

    context 'when using OpenTofu' do
      it 'runs convox with a PATH where terraform is tofu' do
        context.terraform_binary = '/opt/tofu/bin/tofu'
        outputs = {}
        executor.on('/opt/tofu/bin/tofu', 'output', '-json') { JSON.generate(outputs) }
        executor.on('convox', 'rack', 'install') do |call|
          shim = call.env.fetch('PATH').split(File::PATH_SEPARATOR).first
          expect(File.readlink(File.join(shim, 'terraform'))).to eq '/opt/tofu/bin/tofu'
          create_rack_dir('test-rack')
          outputs = installed_outputs
          ''
        end

        client.install_convox
      end
    end
  end

  describe '#validate_convox_rack_and_write_current!' do
    it 'switches to the rack' do
      create_rack_dir('test-rack')
      @tf_outputs = installed_outputs
      executor.on('convox', 'switch', 'test-rack') { "Switched to test-rack\n" }

      expect(client.validate_convox_rack_and_write_current!).to eq 'test-rack'
      expect(executor.commands).to include 'convox switch test-rack'
    end

    it 'skips when the rack is already current' do
      create_rack_dir('test-rack')
      @tf_outputs = installed_outputs
      File.write(File.join(ENV.fetch('CONVOX_CONFIG'), 'current'), '{"name":"test-rack","type":"terraform"}')

      client.validate_convox_rack_and_write_current!
      expect(executor.calls_matching('convox', 'switch')).to be_empty
    end

    it 'fails when the rack is not installed' do
      expect { client.validate_convox_rack_and_write_current! }
        .to raise_error(ConvoxInstaller::PreconditionFailed, /Could not find rack terraform directory/)
    end
  end

  describe '#validate_convox_rack_api!' do
    before do
      create_rack_dir('test-rack')
      @tf_outputs = installed_outputs
    end

    it 'checks the provider and name' do
      executor.on('convox', 'api', 'get', '/system') do
        JSON.generate(provider: 'aws', name: 'test-rack', version: '3.26.0')
      end
      expect(client.validate_convox_rack_api!).to be true
    end

    it 'fails when the rack is a different one' do
      executor.on('convox', 'api', 'get', '/system') { JSON.generate(provider: 'aws', name: 'other') }
      expect { client.validate_convox_rack_api! }
        .to raise_error(ConvoxInstaller::PreconditionFailed, /Expected name to be 'test-rack', but was: 'other'/)
    end

    it 'waits for the API to answer' do
      attempts = 0
      executor.on('convox', 'api', 'get', '/system') do
        attempts += 1
        attempts < 3 ? ['', 'connection refused', 1] : JSON.generate(provider: 'aws', name: 'test-rack')
      end
      allow(client).to receive(:pause)

      client.validate_convox_rack_api!
      expect(client).to have_received(:pause).with(5).twice
    end
  end

  describe '#create_convox_app!' do
    before do
      create_rack_dir('test-rack')
      @tf_outputs = installed_outputs
    end

    it 'creates the app when it does not exist' do
      apps = []
      executor.on('convox', 'api', 'get', '/apps') { JSON.generate(apps) }
      executor.on('convox', 'apps', 'create', 'myapp') do
        apps << { name: 'myapp' }
        ''
      end

      client.create_convox_app!
      expect(executor.commands).to include 'convox apps create myapp --rack test-rack'
    end

    it 'skips an existing app' do
      executor.on('convox', 'api', 'get', '/apps') { JSON.generate([{ name: 'myapp' }]) }
      client.create_convox_app!
      expect(executor.calls_matching('convox', 'apps', 'create')).to be_empty
    end
  end

  describe '#set_default_app_for_directory!' do
    it 'writes ./.convox/app' do
      Dir.mktmpdir do |dir|
        Dir.chdir(dir) do
          client.set_default_app_for_directory!
          expect(File.read('.convox/app')).to eq "myapp\n"
          client.set_default_app_for_directory!
          expect(step_events.last).to include('status' => 'skipped')
        end
      end
    end
  end

  describe '#add_docker_registry!' do
    before do
      create_rack_dir('test-rack')
      @tf_outputs = installed_outputs
      config.merge!(docker_registry_url: 'registry.example.com', docker_registry_username: 'user',
                    docker_registry_password: 'registry-password-value')
    end

    it 'adds the registry and masks the password in logs' do
      context.masker.add('registry-password-value')
      executor.on('convox', 'api', 'get', '/registries') { '[]' }
      executor.on('convox', 'registries', 'add') { '' }

      client.add_docker_registry!

      expect(executor.commands).to include(
        'convox registries add registry.example.com user registry-password-value --rack test-rack'
      )
      expect(human_output(context)).not_to include 'registry-password-value'
    end

    it 'skips a registry that is already added' do
      executor.on('convox', 'api', 'get', '/registries') { JSON.generate([{ server: 'registry.example.com' }]) }
      client.add_docker_registry!
      expect(executor.calls_matching('convox', 'registries', 'add')).to be_empty
    end
  end

  describe '#set_convox_env!' do
    before do
      create_rack_dir('test-rack')
      @tf_outputs = installed_outputs
      executor.on('convox', 'env', '--app') { "KEEP=same\nCHANGE=old\n" }
    end

    it 'sends only the changed values, on stdin, and returns their names' do
      executor.on('convox', 'env', 'set') { '' }

      changed = client.set_convox_env!({ 'KEEP' => 'same', 'CHANGE' => 'new', 'ADMIN_PASSWORD' => 'super-secret-pw' },
                                       promote: true)

      expect(changed).to eq %w[ADMIN_PASSWORD CHANGE]
      set = executor.calls_matching('convox', 'env', 'set').first
      expect(set.argv).to eq %w[convox env set --app myapp --rack test-rack --promote]
      expect(set.stdin_data).to eq "ADMIN_PASSWORD=super-secret-pw\nCHANGE=new\n"
      expect(events(context).to_s).not_to include 'super-secret-pw'
    end

    it 'skips when nothing changed' do
      expect(client.set_convox_env!('KEEP' => 'same')).to eq []
      expect(executor.calls_matching('convox', 'env', 'set')).to be_empty
    end
  end

  describe '#capture_convox_command!' do
    it 'returns the command output, run with --rack' do
      executor.on('convox', 'build') { "RABCDEFGHIJ\n" }
      expect(client.capture_convox_command!('build --id')).to eq "RABCDEFGHIJ\n"
      expect(executor.calls_matching('convox', 'build').first.argv).to eq %w[convox build --id --rack test-rack]
    end

    it 'raises StepFailed with the command error output' do
      executor.on('convox', 'build') { ['', 'ERROR: no such app', 1] }
      expect { client.capture_convox_command!('build --id') }
        .to raise_error(ConvoxInstaller::StepFailed, /convox build --id --rack test-rack.*no such app/)
    end

    context 'when planning' do
      let(:command) { :plan }

      it 'reports the command and runs nothing' do
        expect(client.capture_convox_command!('build --id')).to be_nil
        expect(executor.calls_matching('convox')).to be_empty
        expect(events(context).find { |e| e['event'] == 'would_run' }['command'])
          .to eq 'convox build --id --rack test-rack'
      end
    end
  end

  describe '#run_convox_command!' do
    it 'runs the command with --rack, without a shell' do
      executor.on('convox', 'env', 'set') { '' }
      client.run_convox_command!('env set FOO="bar baz"')
      expect(executor.calls_matching('convox', 'env', 'set').first.argv)
        .to eq ['convox', 'env', 'set', 'FOO=bar baz', '--rack', 'test-rack']
    end

    it 'raises StepFailed when the command fails' do
      executor.on('convox', 'deploy') { 1 }
      expect { client.run_convox_command!('deploy') }.to raise_error(ConvoxInstaller::StepFailed, /convox deploy/)
    end

    context 'when planning' do
      let(:command) { :plan }

      it 'reports the command and runs nothing' do
        expect(client.run_convox_command!('env set SECRET_KEY_BASE=abcdef123456')).to be_nil
        expect(executor.calls_matching('convox')).to be_empty
        event = events(context).find { |e| e['event'] == 'would_run' }
        expect(event['command']).to eq 'convox env set SECRET_KEY_BASE=[hidden] --rack test-rack'
      end
    end
  end

  describe 'Terraform resources' do
    let(:rack_dir) { create_rack_dir('test-rack') }

    before do
      rack_dir
      @tf_outputs = installed_outputs
      config.merge!(s3_bucket_name: 'docs-1234', database_username: 'app', database_password: 'db-password-value')
    end

    def tf_file(name)
      File.read(File.join(rack_dir, name))
    end

    it 'writes current S3 resources for a new bucket, with CORS from a cors_rule block' do
      config[:s3_bucket_cors_rule] =
        "  cors_rule {\n    allowed_methods = [\"GET\"]\n    allowed_origins = [\"*\"]\n  }"

      client.add_s3_bucket

      s3 = tf_file('s3_bucket.tf')
      expect(s3).to include 'bucket = "test-rack-docs-1234"'
      %w[aws_s3_bucket_public_access_block aws_s3_bucket_ownership_controls
         aws_s3_bucket_server_side_encryption_configuration aws_s3_bucket_versioning
         aws_s3_bucket_lifecycle_configuration aws_s3_bucket_cors_configuration].each do |resource|
        expect(s3).to include "resource \"#{resource}\" \"docs_s3_bucket\""
      end
      expect(s3).to include 'status = "Enabled"'
      expect(s3).to include 'allowed_methods = ["GET"]'
      expect(s3).not_to include 'acl ='
      expect(tf_file('convox_installer.tf')).to include 'region = "us-west-2"'
      expect(File.stat(File.join(rack_dir, 's3_bucket.tf')).mode & 0o777).to eq 0o600
    end

    it 'renders CORS rules given as a list of hashes' do
      config[:s3_bucket_cors_rule] = [{ 'allowed_methods' => %w[PUT POST], 'allowed_origins' => ['https://x.test'],
                                        'max_age_seconds' => 3000 }]
      client.add_s3_bucket
      expect(tf_file('s3_bucket.tf')).to include 'allowed_methods = ["PUT", "POST"]'
      expect(tf_file('s3_bucket.tf')).to include 'max_age_seconds = 3000'
    end

    it 'keeps an existing unversioned bucket as it is' do
      @tf_resources = [terraform_resource('aws_s3_bucket', 'docs_s3_bucket',
                                          'bucket' => 'test-rack-docs-1234', 'versioning' => [{ 'enabled' => false }])]
      client.add_s3_bucket
      s3 = tf_file('s3_bucket.tf')
      expect(s3).to include 'status = "Disabled"'
      expect(s3).not_to include 'aws_s3_bucket_ownership_controls'
      expect(s3).not_to include 'aws_s3_bucket_lifecycle_configuration'
      expect(s3).not_to include 'aws_s3_bucket_cors_configuration'
    end

    it 'writes an encrypted Postgres 17 database for a new install' do
      client.add_rds_database
      rds = tf_file('rds.tf')
      expect(rds).to include 'identifier                  = "test-rack-rds-ab12cd34"'
      expect(rds).to include 'engine_version              = "17"'
      expect(rds).to include 'storage_encrypted           = true'
      expect(rds).to include 'storage_type                = "gp3"'
      expect(rds).to include 'deletion_protection         = true'
      expect(rds).to include 'password                    = "db-password-value"'
      expect(rds).to include 'cidr_blocks = [data.aws_vpc.convox_installer_rack.cidr_block]'
    end

    it 'generates and saves a database password when none is set' do
      config.delete(:database_password)
      saved = {}
      client = described_class.new(context: context, config: config, on_config_change: ->(k, v) { saved[k] = v })
      client.add_rds_database
      expect(config[:database_password]).to match(/\A\h{32}\z/)
      expect(saved).to eq(database_password: config[:database_password])
    end

    it 'keeps the running engine version and settings of an existing database' do
      @tf_resources = [terraform_resource('aws_db_instance', 'rds_database',
                                          'engine' => 'postgres', 'engine_version' => '15.7',
                                          'instance_class' => 'db.t3.medium', 'allocated_storage' => 50,
                                          'storage_type' => 'gp2', 'storage_encrypted' => false,
                                          'multi_az' => true, 'backup_retention_period' => 1, 'username' => 'app')]
      executor.on('aws', 'rds', 'describe-db-instances') { "15.12\n" }

      client.add_rds_database

      rds = tf_file('rds.tf')
      expect(rds).to include 'engine_version              = "15.12"'
      expect(rds).to include 'instance_class              = "db.t3.medium"'
      expect(rds).to include 'allocated_storage           = 50'
      expect(rds).to include 'storage_type                = "gp2"'
      expect(rds).to include 'storage_encrypted           = false'
      expect(rds).to include 'backup_retention_period     = 1'
    end

    it 'refuses a setting that would replace an existing database' do
      @tf_resources = [terraform_resource('aws_db_instance', 'rds_database', 'storage_encrypted' => false)]
      config[:database_storage_encrypted] = 'true'
      expect { client.add_rds_database }.to raise_error(ConvoxInstaller::PreconditionFailed, /would replace/)
    end

    it 'writes a Redis replication group with TLS and AUTH for a new install' do
      client.add_elasticache_cluster
      redis = tf_file('elasticache.tf')
      expect(redis).to include 'resource "aws_elasticache_replication_group" "redis"'
      expect(redis).to include 'replication_group_id       = "test-rack-redis-ab12cd34"'
      expect(redis).to include 'transit_encryption_enabled = true'
      expect(redis).to include "auth_token                 = \"#{config[:elasticache_auth_token]}\""
      expect(config[:elasticache_auth_token]).to match(/\A\h{64}\z/)
    end

    it 'keeps the 3.x cluster when it exists' do
      @tf_resources = [terraform_resource('aws_elasticache_cluster', 'elasticache_cluster',
                                          'engine' => 'redis', 'engine_version' => '7.1',
                                          'node_type' => 'cache.t3.small', 'num_cache_nodes' => 1, 'port' => 6379)]
      client.add_elasticache_cluster
      redis = tf_file('elasticache.tf')
      expect(redis).to include 'resource "aws_elasticache_cluster" "elasticache_cluster"'
      expect(redis).to include 'cluster_id      = "test-rack-elasticache-ab12cd34"'
      expect(redis).to include 'node_type       = "cache.t3.small"'
      expect(config).not_to have_key(:elasticache_auth_token)
    end

    it 'skips writing files that are unchanged' do
      client.add_rds_database
      client.add_rds_database
      expect(step_events.last).to include('step' => 'terraform_rds_database', 'status' => 'skipped')
    end

    context 'when planning' do
      let(:command) { :plan }

      it 'reports the files and resources without writing them' do
        client.add_rds_database
        expect(File.exist?(File.join(rack_dir, 'rds.tf'))).to be false
        expect(step_events.last).to include(
          'step' => 'terraform_rds_database', 'status' => 'pending', 'action' => 'create',
          'files' => ['convox_installer.tf', 'rds.tf'], 'resources' => { 'aws_db_instance.rds_database' => 'missing' }
        )
      end
    end

    describe '#apply_terraform_update!' do
      it 'plans, then applies the saved plan' do
        executor.on('/usr/bin/terraform', 'plan') { 2 }
        executor.on('/usr/bin/terraform', 'apply') { '' }

        client.apply_terraform_update!

        plan = executor.calls_matching('/usr/bin/terraform', 'plan').first
        plan_file = plan.argv.find { |a| a.start_with?('-out=') }.delete_prefix('-out=')
        expect(plan.argv).to include('-detailed-exitcode', '-input=false')
        expect(plan.chdir).to eq rack_dir
        expect(executor.calls_matching('/usr/bin/terraform', 'apply').first.argv.last).to eq plan_file
        expect(step_events.last).to include('step' => 'terraform_apply', 'status' => 'done')
      end

      it 'skips the apply when there are no changes' do
        executor.on('/usr/bin/terraform', 'plan') { 0 }
        client.apply_terraform_update!
        expect(executor.calls_matching('/usr/bin/terraform', 'apply')).to be_empty
        expect(step_events.last).to include('status' => 'skipped')
      end

      it 'fails when the plan fails' do
        executor.on('/usr/bin/terraform', 'plan') { 1 }
        expect { client.apply_terraform_update! }.to raise_error(ConvoxInstaller::StepFailed, 'terraform plan failed')
      end

      it 'stops when a 3.x s3_bucket.tf still configures the provider' do
        File.write(File.join(rack_dir, 's3_bucket.tf'), "provider \"aws\" {\n  region = \"us-west-2\"\n}\n")
        expect { client.apply_terraform_update! }.to raise_error(ConvoxInstaller::PreconditionFailed, /s3_bucket.tf/)
      end
    end

    describe 'resource details' do
      before do
        @tf_resources = [
          terraform_resource('aws_s3_bucket', 'docs_s3_bucket', 'bucket' => 'test-rack-docs-1234'),
          terraform_resource('aws_iam_access_key', 'docspring_user_access_key',
                             'id' => 'AKIAAPP', 'secret' => 'app-secret-key-value'),
          terraform_resource('aws_db_instance', 'rds_database',
                             'username' => 'app', 'password' => 'p@ss/word', 'endpoint' => 'db.example:5432',
                             'address' => 'db.example', 'port' => 5432),
          terraform_resource('aws_elasticache_replication_group', 'redis',
                             'primary_endpoint_address' => 'redis.example', 'port' => 6379,
                             'transit_encryption_enabled' => true, 'auth_token' => 'redis-token-value')
        ]
      end

      it 'returns the S3 bucket and its access key' do
        expect(client.s3_bucket_details).to eq(access_key_id: 'AKIAAPP', secret_access_key: 'app-secret-key-value',
                                               name: 'test-rack-docs-1234')
      end

      it 'returns a Postgres URL with the credentials encoded' do
        expect(client.rds_details[:postgres_url]).to eq 'postgres://app:p%40ss%2Fword@db.example:5432/app'
      end

      it 'returns a TLS Redis URL with the auth token' do
        expect(client.elasticache_details[:redis_url]).to eq 'rediss://:redis-token-value@redis.example:6379/0'
      end

      it 'returns a plain Redis URL for the 3.x cluster' do
        @tf_resources = [terraform_resource('aws_elasticache_cluster', 'elasticache_cluster',
                                            'cache_nodes' => [{ 'address' => 'old.example', 'port' => 6379 }])]
        expect(client.elasticache_details[:redis_url]).to eq 'redis://old.example:6379/0'
      end

      it 'explains what to do when a resource does not exist yet' do
        @tf_resources = []
        expect do
          client.rds_details
        end.to raise_error(ConvoxInstaller::PreconditionFailed, /aws_db_instance.rds_database/)
      end

      context 'when planning' do
        let(:command) { :plan }

        it 'raises NotYetAvailable for a missing resource' do
          @tf_resources = []
          expect { client.rds_details }.to raise_error(ConvoxInstaller::NotYetAvailable)
        end
      end
    end

    it 'finds the default service domain from the rack API URL' do
      expect(client.default_service_domain_name).to eq 'web.myapp.abc123def456.convox.cloud'
    end
  end
end
