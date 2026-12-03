# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ConvoxInstaller::Requirements do
  let(:executor) { FakeExecutor.new }
  let(:context) { build_context(executor: executor) }
  let(:convox_version) { '3.26.0' }
  let(:terraform_version) { '1.13.4' }
  let(:found) { { 'convox' => '/usr/local/bin/convox', 'aws' => '/usr/bin/aws', 'terraform' => '/usr/bin/terraform' } }
  let(:requirements) { described_class.new(context: context) }

  before do
    executor.on('convox', '--version') { "#{convox_version}\n" }
    executor.on('aws', '--version') { 'aws-cli/2.31.0 Python/3.13.0 Darwin/25.0.0 exe/arm64' }
    executor.on('/usr/bin/terraform', 'version', '-json') { JSON.generate(terraform_version: terraform_version) }
    executor.on('/usr/bin/tofu', 'version', '-json') { JSON.generate(terraform_version: '1.10.6') }
    allow(requirements).to receive(:find_command) { |command| found[command] }
  end

  it 'passes with convox 3, AWS CLI 2 and terraform 1.6 or later' do
    expect(requirements.ensure_requirements!).to be true
    expect(context.terraform_binary).to eq '/usr/bin/terraform'
  end

  it 'falls back to OpenTofu' do
    found.delete('terraform')
    found['tofu'] = '/usr/bin/tofu'
    requirements.ensure_requirements!
    expect(context.terraform_binary).to eq '/usr/bin/tofu'
  end

  it 'uses the terraform_binary setting' do
    found['tofu'] = '/usr/bin/tofu'
    described_class.new(context: context, terraform_binary: 'tofu').tap do |req|
      allow(req).to receive(:find_command) { |command| found[command] }
      req.ensure_requirements!
    end
    expect(context.terraform_binary).to eq '/usr/bin/tofu'
  end

  context 'with missing tools on macOS' do
    it 'lists them with Homebrew and download hints' do
      allow(ConvoxInstaller::Platform).to receive(:os).and_return(:macos)
      found.delete('convox')
      found.delete('terraform')

      expect { requirements.ensure_requirements! }.to raise_error(ConvoxInstaller::PreconditionFailed) do |error|
        expect(error.exit_code).to eq 3
        expect(error.message).to include 'Missing: convox, terraform.'
        expect(error.next_step).to include 'releases/latest/download/convox-macos'
        expect(error.next_step).to include 'brew install hashicorp/tap/terraform'
        expect(error.next_step).to include 'brew install opentofu'
      end
    end
  end

  context 'with missing tools on Linux' do
    it 'gives Linux instructions' do
      allow(ConvoxInstaller::Platform).to receive(:os).and_return(:linux)
      found.delete('aws')

      expect { requirements.ensure_requirements! }.to raise_error(ConvoxInstaller::PreconditionFailed) do |error|
        expect(error.next_step).to include 'aws: see https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html'
      end
    end
  end

  context 'with a Convox v2 CLI' do
    let(:convox_version) { '20210208170413' }

    it 'explains that v3 is needed' do
      expect { requirements.ensure_requirements! }.to raise_error(
        ConvoxInstaller::PreconditionFailed,
        'This installer needs Convox CLI version 3.x.x. Your Convox CLI version is: "20210208170413"'
      )
    end
  end

  context 'with a Convox CLI built from source' do
    let(:convox_version) { 'dev' }

    it 'warns and carries on' do
      expect(requirements.ensure_requirements!).to be true
      expect(human_output(context)).to include 'built from source'
    end
  end

  context 'with terraform older than 1.6' do
    let(:terraform_version) { '1.5.7' }

    it 'asks for an upgrade' do
      expect { requirements.ensure_requirements! }.to raise_error(ConvoxInstaller::PreconditionFailed, /1.6.0 or later/)
    end
  end

  it 'rejects AWS CLI v1' do
    executor.on('aws', '--version') { ['', 'aws-cli/1.29.0 Python/3.11 Linux/6.1 botocore/1.31.0', 0] }
    expect do
      requirements.ensure_requirements!
    end.to raise_error(ConvoxInstaller::PreconditionFailed, /AWS CLI version 2.9.0/)
  end
end
