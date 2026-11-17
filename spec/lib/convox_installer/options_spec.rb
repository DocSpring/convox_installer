# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ConvoxInstaller::Options do
  def parse(*argv, env: {})
    described_class.parse(argv, settings: { stack_name: 'Convox Stack Name', docspring_license: 'License' }, env: env,
                                program_name: 'install.rb')
  end

  it 'defaults to install, interactive, human output' do
    options = parse
    expect(options.command).to eq :install
    expect(options.json?).to be false
    expect(options.assume_yes?).to be false
    expect(options.dry_run?).to be false
  end

  it 'parses the commands' do
    expect(parse('apply').command).to eq :install
    expect(parse('plan').command).to eq :plan
    expect(parse('status').command).to eq :status
    expect(parse('status').dry_run?).to be true
  end

  it 'parses flags and settings' do
    options = parse('plan', '--json', '--yes', '--config', '/tmp/x.json', '--stack-name', 'prod',
                    '--docspring-license', 'abc', '--set', 'database-instance-class=db.t4g.small', '--debug')
    expect(options.json?).to be true
    expect(options.assume_yes?).to be true
    expect(options.config_path).to eq '/tmp/x.json'
    expect(options.log_level).to eq Logger::DEBUG
    expect(options.settings).to eq(stack_name: 'prod', docspring_license: 'abc',
                                   database_instance_class: 'db.t4g.small')
  end

  it 'has flags for the gem settings' do
    expect(parse('--aws-profile', 'sso', '--terraform-binary', 'tofu').settings)
      .to eq(aws_profile: 'sso', terraform_binary: 'tofu')
  end

  it 'reads options from the environment' do
    options = parse(env: { 'CONVOX_INSTALLER_NON_INTERACTIVE' => '1', 'CONVOX_INSTALLER_JSON' => 'true',
                           'CONVOX_INSTALLER_CONFIG' => '/srv/config.json' })
    expect(options.assume_yes?).to be true
    expect(options.json?).to be true
    expect(options.config_path).to eq '/srv/config.json'
  end

  it 'treats the 3.x AUTOSTART_CONVOX_INSTALLATION variable as --yes' do
    expect(parse(env: { 'AUTOSTART_CONVOX_INSTALLATION' => '1' }).assume_yes?).to be true
  end

  it 'rejects unknown options and commands with exit code 2' do
    expect { parse('--nope') }.to raise_error(ConvoxInstaller::UsageError, /invalid option: --nope/) do |error|
      expect(error.exit_code).to eq 2
      expect(error.next_step).to include 'ruby install.rb --help'
    end
    expect { parse('destroy') }.to raise_error(ConvoxInstaller::UsageError, /Unknown command: destroy/)
    expect { parse('--set', 'novalue') }.to raise_error(ConvoxInstaller::UsageError, /KEY=VALUE/)
  end

  it 'documents the settings, environment variables and exit codes in --help' do
    help = parse.help_text
    expect(help).to include '--stack-name VALUE', 'Convox Stack Name', '--aws-profile VALUE', 'CONVOX_INSTALLER_<KEY>'
    expect(help).to include '2 missing or invalid input, 3 precondition failed'
  end
end
