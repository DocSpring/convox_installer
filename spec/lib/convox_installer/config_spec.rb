# frozen_string_literal: true

require 'spec_helper'
require 'securerandom'

RSpec.describe ConvoxInstaller::Config do
  let(:dir) { Dir.mktmpdir('installer-config-') }
  let(:path) { File.join(dir, '.installer_config.json') }
  let(:settings) { {} }
  let(:assume_yes) { false }
  let(:context) { build_context(settings: settings, assume_yes: assume_yes, config_path: path) }
  let(:input) { StringIO.new }
  let(:output) { StringIO.new }
  let(:highline) { HighLine.new(input, output) }

  after { FileUtils.rm_rf(dir) }

  def build(env: {}, interactive: true, prompts: nil, **options)
    described_class.new(context: context, env: env, interactive: interactive, highline: highline,
                        prompts: prompts || described_class::DEFAULT_PROMPTS, **options)
  end

  def answer(*lines)
    input << lines.join("\n") << "\n"
    input.rewind
  end

  def saved
    JSON.parse(File.read(path))
  end

  it 'loads the saved config from the config file' do
    File.write(path, '{ "config": { "aws_region": "us-west-2", "stack_name": "saved" } }')
    config = build
    expect(config.config).to eq(aws_region: 'us-west-2', stack_name: 'saved')
    expect(config.sources[:aws_region]).to eq :file
  end

  it 'reads environment variables, the CONVOX_INSTALLER_ prefix first' do
    File.write(path, '{ "config": { "aws_region": "us-west-2" } }')
    env = { 'AWS_REGION' => 'eu-west-1', 'CONVOX_INSTALLER_STACK_NAME' => 'prefixed', 'STACK_NAME' => 'plain',
            'AWS_DEFAULT_REGION' => 'ap-south-1' }
    config = build(env: env)
    expect(config[:aws_region]).to eq 'eu-west-1'
    expect(config[:stack_name]).to eq 'prefixed'
    expect(config.sources[:stack_name]).to eq :'env:CONVOX_INSTALLER_STACK_NAME'
  end

  context 'with flags' do
    let(:settings) { { stack_name: 'from-flag' } }

    it 'gives them precedence over the environment and the file' do
      File.write(path, '{ "config": { "stack_name": "from-file" } }')
      config = build(env: { 'STACK_NAME' => 'from-env' })
      expect(config[:stack_name]).to eq 'from-flag'
      expect(config.sources[:stack_name]).to eq :flag
    end
  end

  it 'reads prefixed environment variables for the gem settings that have no prompt' do
    config = build(env: { 'CONVOX_INSTALLER_DATABASE_INSTANCE_CLASS' => 'db.t4g.small', 'AWS_PROFILE' => 'prod' })
    expect(config[:database_instance_class]).to eq 'db.t4g.small'
    expect(config[:aws_profile]).to eq 'prod'
  end

  it 'ignores bare names for the gem settings, which other tools use' do
    config = build(env: { 'DATABASE_PASSWORD' => 'another-projects-password', 'DATABASE_USERNAME' => 'someone' })
    expect(config[:database_password]).to be_nil
    expect(config[:database_username]).to be_nil
  end

  it 'reads bare names for settings the script prompts for' do
    config = build(env: { 'DATABASE_USERNAME' => 'from-env' }, prompts: [{ key: :database_username }])
    expect(config[:database_username]).to eq 'from-env'
  end

  it 'explains an invalid config file' do
    File.write(path, '{ not json')
    expect { build }.to raise_error(ConvoxInstaller::PreconditionFailed, /not valid JSON/)
  end

  describe 'non-interactive runs' do
    let(:assume_yes) { true }
    let(:secret_env) do
      { 'DOCKER_REGISTRY_PASSWORD' => 'registry-pw-value', 'DOCSPRING_LICENSE' => 'license-value-1234' }
    end
    let(:prompts) do
      described_class::DEFAULT_PROMPTS + [
        { key: :docker_registry_password, title: 'Docker Registry Password' },
        { key: :docspring_license, title: 'License' },
        { key: :admin_password, value: -> { 'generated-admin-pw' } }
      ]
    end

    it 'uses defaults and generated values, and lists the missing settings' do
      config = build(interactive: false, prompts: prompts)
      expect { config.prompt_for_config }.to raise_error(ConvoxInstaller::MissingInput) do |error|
        expect(error.missing).to eq %w[docker_registry_password docspring_license]
        expect(error.exit_code).to eq 2
        expect(error.message).to eq 'Missing settings: docker_registry_password, docspring_license.'
        expect(error.next_step).to include '--docker-registry-password VALUE (or DOCKER_REGISTRY_PASSWORD=VALUE)'
      end
      expect(config.config).to include(stack_name: 'convox', aws_region: 'us-east-1', instance_type: 't3.medium',
                                       admin_password: 'generated-admin-pw')
      expect(config.sources[:stack_name]).to eq :default
    end

    it 'starts without asking when everything is set' do
      config = build(interactive: false, prompts: prompts,
                     env: secret_env)
      expect(config.prompt_for_config).to include(docker_registry_password: 'registry-pw-value')
    end

    it 'reports invalid values' do
      config = build(interactive: false, env: { 'STACK_NAME' => 'Bad_Name', 'AWS_REGION' => 'nowhere' })
      expect { config.prompt_for_config }.to raise_error(ConvoxInstaller::MissingInput) do |error|
        expect(error.invalid.keys).to eq %w[stack_name aws_region]
        expect(error.message).to include 'stack_name must start with a lowercase letter'
      end
    end

    it 'emits the settings with secrets masked' do
      config = build(interactive: false, prompts: prompts,
                     env: secret_env)
      config.prompt_for_config
      event = events(context).find { |e| e['event'] == 'config' }
      expect(event['settings']).to include('stack_name' => 'convox', 'docker_registry_password' => '[hidden]',
                                           'docspring_license' => '[hidden]')
      expect(event['sources']).to include('docker_registry_password' => 'env:DOCKER_REGISTRY_PASSWORD')
      expect(events(context).to_s).not_to include('registry-pw-value')
    end
  end

  context 'when not interactive and not told to start' do
    it 'asks for --yes instead of prompting' do
      config = build(interactive: false)
      expect { config.prompt_for_config }.to raise_error(ConvoxInstaller::MissingInput) do |error|
        expect(error.missing).to eq ['confirmation']
        expect(error.next_step).to include '--yes'
      end
    end

    it 'needs no confirmation for plan and status' do
      config = build(interactive: false)
      expect(config.prompt_for_config(confirm: false)).to include(stack_name: 'convox')
    end
  end

  it 'prompts for the settings, and re-prompts to correct mistakes' do
    answer('', '', 'c5.xlarge', 'n', 'convox-test', 'us-north-1', 't3.medium', 'y')
    allow(SecureRandom).to receive(:hex).with(4).and_return('a1b2c3d4')

    config = build
    expect(config.config).to eq({})
    config.prompt_for_config(summary: ->(_c) { [['AWS Account', '123456789012']] })

    expect(config.config).to eq(stack_name: 'convox-test', aws_region: 'us-north-1', instance_type: 't3.medium',
                                random_id: 'a1b2c3d4')
    stripped_output = output.string.lines.map(&:rstrip).join("\n")
    expect(stripped_output).to include <<~TEXT.strip
      SUMMARY
      ============================================

          AWS Account:         123456789012
          Convox Stack Name:   convox
          AWS Region:          us-east-1
          EC2 Instance Type:   c5.xlarge
    TEXT
    expect(stripped_output).to include 'Convox Stack Name:   convox-test'
    expect(stripped_output).to include "We've saved your configuration to: #{path}"
    expect(stripped_output.scan('Would you like to start the Convox installation?').length).to eq 2
    expect(saved).to eq('convox_installer_version' => ConvoxInstaller::VERSION,
                        'config' => config.config.transform_keys(&:to_s))
    expect(File.stat(path).mode & 0o777).to eq 0o600
  end

  it 'prompts for custom settings and masks secrets in the summary' do
    custom_prompts = described_class::DEFAULT_PROMPTS + [
      { section: 'ECR Authentication', info: 'You should have received these by email.' },
      { key: :docker_registry_username, title: 'Docker Registry Access Key ID' },
      { key: :docker_registry_password, title: 'Docker Registry Secret Access Key' },
      { key: :admin_email, title: 'Admin Email', prompt: 'Admin email address', default: 'admin@example.com' },
      { key: :admin_password, title: 'Admin Password', value: ->(_c) { SecureRandom.hex(8) } }
    ]
    answer('', '', '', 'bob', 'registry-secret-1234567890', '', 'y')
    allow(SecureRandom).to receive(:hex).and_call_original
    allow(SecureRandom).to receive(:hex).with(8).and_return('99a6f67de0c7a117')

    config = build(prompts: custom_prompts)
    config.prompt_for_config

    expect(config.config).to include(docker_registry_username: 'bob',
                                     docker_registry_password: 'registry-secret-1234567890',
                                     admin_email: 'admin@example.com', admin_password: '99a6f67de0c7a117')
    expect(output.string).to include 'ECR Authentication'
    expect(output.string).to include 'You should have received these by email.'
    expect(output.string).to include 'Docker Registry Secret Access Key:   ********7890'
    expect(output.string).to include 'Admin Password:                      ********a117'
    expect(output.string).not_to include 'registry-secret-1234567890'
  end

  it 'stops with exit code 5 when the input ends at a prompt' do
    answer('')
    input.truncate(0)
    config = build
    expect { config.prompt_for_config }.to raise_error(ConvoxInstaller::Cancelled) { |e| expect(e.exit_code).to eq 5 }
  end

  it 'keeps AWS credentials from the environment out of the file' do
    config = build(env: { 'AWS_ACCESS_KEY_ID' => 'AKIAENV', 'AWS_SECRET_ACCESS_KEY' => 'env-secret-value' })
    config[:stack_name] = 'saved'
    expect(saved['config']).to eq('stack_name' => 'saved')
    expect(config[:aws_secret_access_key]).to eq 'env-secret-value'
  end

  it 'keeps AWS credentials that were already in the file (3.x installs)' do
    File.write(path, '{ "config": { "aws_access_key_id": "AKIAOLD", "aws_secret_access_key": "old-secret" } }')
    config = build
    config[:stack_name] = 'saved'
    expect(saved['config']).to include('aws_access_key_id' => 'AKIAOLD', 'aws_secret_access_key' => 'old-secret')
  end

  it 'treats keys that look like secrets as secrets, unless a prompt says otherwise' do
    config = build(prompts: [{ key: :public_token, secret: false }, { key: :plain }])
    expect(config.secret?(:public_token)).to be false
    expect(config.secret?(:admin_password)).to be true
    expect(config.secret?(:docspring_license)).to be true
    expect(config.secret?(:plain)).to be false
  end
end
