# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ConvoxInstaller::Platform do
  it 'detects the operating system' do
    expect(described_class.os('darwin24')).to eq :macos
    expect(described_class.os('linux-gnu')).to eq :linux
    expect(described_class.os('mingw32')).to eq :windows
  end

  describe '.convox_config_dir' do
    it 'uses CONVOX_CONFIG first' do
      expect(described_class.convox_config_dir(env: { 'CONVOX_CONFIG' => '/srv/convox', 'XDG_CONFIG_HOME' => '/x' }))
        .to eq '/srv/convox'
    end

    it 'uses XDG_CONFIG_HOME on any OS' do
      expect(described_class.convox_config_dir(env: { 'XDG_CONFIG_HOME' => '/home/me/.cfg' }, os: :macos))
        .to eq '/home/me/.cfg/convox'
    end

    it 'uses ~/Library/Preferences/convox on macOS and ~/.config/convox on Linux' do
      expect(described_class.convox_config_dir(env: {}, os: :macos))
        .to eq File.expand_path('~/Library/Preferences/convox')
      expect(described_class.convox_config_dir(env: {}, os: :linux)).to eq File.expand_path('~/.config/convox')
    end
  end

  it 'gives install hints for each OS and CPU' do
    expect(described_class.install_hint('convox', os: :linux, arm64: true)).to include 'convox-linux-arm64'
    expect(described_class.install_hint('convox', os: :macos, arm64: false)).to include 'convox-macos -o'
    expect(described_class.install_hint('aws', os: :macos)).to eq 'brew install awscli'
  end
end
