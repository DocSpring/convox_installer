# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ConvoxInstaller::Masker do
  let(:masker) { described_class.new }

  it 'masks registered secrets' do
    masker.add('hunter2-password')
    expect(masker.mask('the password is hunter2-password')).to eq 'the password is [hidden]'
  end

  it 'ignores very short values' do
    masker.add('ab')
    expect(masker.mask('tab')).to eq 'tab'
  end

  it 'masks credentials in URLs' do
    expect(masker.mask('DATABASE_URL is postgres://app:s3cr3t@db.example:5432/app'))
      .to eq 'DATABASE_URL is postgres://app:[hidden]@db.example:5432/app'
    expect(masker.mask('https://convox:token123@api.x.convox.cloud')).to eq 'https://convox:[hidden]@api.x.convox.cloud'
  end

  it 'masks secret-looking assignments' do
    expect(masker.mask('env set ADMIN_PASSWORD=abc SECRET_KEY_BASE="x y" NAME=ok'))
      .to eq 'env set ADMIN_PASSWORD=[hidden] SECRET_KEY_BASE=[hidden] NAME=ok'
  end

  it 'masks nested data' do
    masker.add('top-secret-value')
    expect(masker.mask_data({ a: ['top-secret-value', 1], b: { c: 'x top-secret-value' } }))
      .to eq({ a: ['[hidden]', 1], b: { c: 'x [hidden]' } })
  end

  it 'shows the last four characters of long secrets in summaries' do
    expect(described_class.display('0123456789abcdef1234')).to eq '********1234'
    expect(described_class.display('short')).to eq '********'
    expect(described_class.display('')).to eq ''
  end
end
