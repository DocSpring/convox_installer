# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ConvoxInstaller::Shell do
  let(:executor) { FakeExecutor.new }
  let(:context) { build_context(executor: executor) }
  let(:shell) { context.shell }

  it 'captures output through the executor, with stdin closed' do
    executor.on('convox', 'api', 'get') { ['[]', '', 0] }
    result = shell.capture(%w[convox api get /apps], env: { 'A' => 1 })
    expect(result).to be_success
    expect(result.stdout).to eq '[]'
    expect(executor.calls.first.env).to eq('A' => '1')
    expect(executor.calls.first.stdin_data).to eq ''
  end

  it 'streams output to the human log, masked' do
    context.masker.add('streamed-secret')
    executor.on('terraform') { "line one streamed-secret\n" }
    result = shell.stream(%w[terraform apply])
    expect(result.exit_code).to eq 0
    expect(human_output(context)).to include 'line one [hidden]'
  end

  it 'splits legacy command strings into arguments' do
    executor.on('convox') { '' }
    shell.stream('convox env set FOO="a b"')
    expect(executor.calls.first.argv).to eq ['convox', 'env', 'set', 'FOO=a b']
  end

  it 'displays commands with secret arguments masked' do
    expect(shell.display(['convox', 'env', 'set', 'DOCSPRING_LICENSE=abc123', 'NAME=a b']))
      .to eq 'convox env set DOCSPRING_LICENSE=[hidden] NAME\\=a\\ b'
  end

  it 'finds executables on PATH without running anything' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'fake-tool')
      File.write(path, '')
      File.chmod(0o755, path)
      original = ENV.fetch('PATH', nil)
      ENV['PATH'] = dir
      expect(shell.which('fake-tool')).to eq path
      expect(shell.which('missing-tool')).to be_nil
    ensure
      ENV['PATH'] = original
    end
  end

  it 'refuses to run real commands in specs' do
    expect { described_class.new(reporter: context.reporter, masker: context.masker).capture(%w[ls]) }
      .to raise_error(/real command/)
  end
end
