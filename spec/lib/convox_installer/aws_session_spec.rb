# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ConvoxInstaller::AwsSession do
  let(:executor) { FakeExecutor.new }
  let(:context) { build_context(executor: executor) }
  let(:config) { { aws_region: 'eu-west-1' } }
  let(:session) { described_class.new(context: context, config: config) }

  before { stub_aws(executor) }

  it 'resolves the credential chain into environment variables' do
    expect(session.env).to eq(
      'AWS_REGION' => 'eu-west-1',
      'AWS_DEFAULT_REGION' => 'eu-west-1',
      'AWS_ACCESS_KEY_ID' => 'ASIAEXAMPLE',
      'AWS_SECRET_ACCESS_KEY' => 'exported-secret-key-value',
      'AWS_SESSION_TOKEN' => 'exported-session-token-value'
    )
    session.env
    expect(executor.calls_matching('aws', 'configure', 'export-credentials').length).to eq 1
  end

  it 'passes the profile to the AWS CLI' do
    config[:aws_profile] = 'customer-sso'
    session.env
    expect(executor.calls_matching('aws', 'configure').first.env).to include('AWS_PROFILE' => 'customer-sso')
    expect(session.credential_source).to eq 'AWS CLI credential chain (profile customer-sso)'
  end

  it 'masks the exported secrets' do
    session.env
    expect(context.masker.mask('key exported-secret-key-value')).to eq 'key [hidden]'
  end

  it 'refreshes credentials that are about to expire' do
    executor.on('aws', 'configure', 'export-credentials') do
      JSON.generate(AccessKeyId: 'ASIA1', SecretAccessKey: 'secret-one-value', SessionToken: 'token-one-value',
                    Expiration: (Time.now + 60).utc.iso8601)
    end
    session.env
    session.env
    expect(executor.calls_matching('aws', 'configure').length).to eq 2
  end

  it 'reports the account and principal' do
    expect(session.identity).to eq(account: '123456789012', arn: 'arn:aws:sts::123456789012:assumed-role/Admin/me',
                                   user_id: 'AROAEXAMPLE:me')
    expect(session.summary_lines.map(&:first)).to eq ['AWS Account', 'AWS Principal', 'AWS Credentials']
  end

  it 'explains how to sign in when there are no credentials' do
    executor.on('aws', 'configure', 'export-credentials') do
      ['', 'Error when retrieving token from sso: Token has expired and refresh failed', 255]
    end
    config[:aws_profile] = 'prod'
    expect { session.env }.to raise_error(ConvoxInstaller::PreconditionFailed) do |error|
      expect(error.message).to include 'Token has expired'
      expect(error.next_step).to include 'aws sso login --profile prod'
    end
  end

  it 'stops when the credentials are for a different account' do
    expect { session.verify_account!('999999999999') }
      .to raise_error(ConvoxInstaller::PreconditionFailed, /belong to account 123456789012.*uses account 999999999999/)
    expect { session.verify_account!('123456789012') }.not_to raise_error
  end
end
