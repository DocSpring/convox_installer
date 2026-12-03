# frozen_string_literal: true

require 'rbconfig'

module ConvoxInstaller
  # Operating system details: where the Convox CLI keeps its settings and how to install
  # the tools the installer needs.
  module Platform
    module_function

    def os(host_os = RbConfig::CONFIG['host_os'])
      case host_os
      when /darwin|mac os/i then :macos
      when /linux/i then :linux
      when /mswin|mingw|cygwin/i then :windows
      else :other
      end
    end

    def arm64?(host_cpu = RbConfig::CONFIG['host_cpu'])
      host_cpu.to_s.match?(/arm64|aarch64/i)
    end

    # The Convox CLI (v3) keeps its settings, including each rack's Terraform directory,
    # in its config directory: $CONVOX_CONFIG if set, otherwise convox/ under the XDG
    # config home. On macOS that is ~/Library/Preferences/convox, on Linux ~/.config/convox
    # (both honour $XDG_CONFIG_HOME).
    def convox_config_dir(env: ENV, os: self.os)
      return File.expand_path(env['CONVOX_CONFIG']) if present?(env['CONVOX_CONFIG'])
      return File.join(File.expand_path(env['XDG_CONFIG_HOME']), 'convox') if present?(env['XDG_CONFIG_HOME'])

      if os == :macos
        File.expand_path('~/Library/Preferences/convox')
      else
        File.expand_path('~/.config/convox')
      end
    end

    INSTALL_HINTS = {
      'convox' => {
        macos: 'curl -L https://github.com/convox/convox/releases/latest/download/convox-macos%<arm>s ' \
               '-o /tmp/convox && sudo install -m 755 /tmp/convox /usr/local/bin/convox',
        linux: 'curl -L https://github.com/convox/convox/releases/latest/download/convox-linux%<arm>s ' \
               '-o /tmp/convox && sudo install -m 755 /tmp/convox /usr/local/bin/convox',
        docs: 'https://docs.convox.com/installation/cli'
      },
      'aws' => {
        macos: 'brew install awscli',
        linux: 'see https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html',
        docs: 'https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html'
      },
      'terraform' => {
        macos: 'brew install hashicorp/tap/terraform   (or OpenTofu: brew install opentofu)',
        linux: 'see https://developer.hashicorp.com/terraform/install   ' \
               '(or OpenTofu: https://opentofu.org/docs/intro/install/)',
        docs: 'https://developer.hashicorp.com/terraform/install'
      }
    }.freeze

    def install_hint(tool, os: self.os, arm64: arm64?)
      hints = INSTALL_HINTS.fetch(tool)
      hint = hints[os] || hints[:docs]
      format(hint, arm: arm64 ? '-arm64' : '')
    end

    def present?(value)
      !value.nil? && !value.to_s.strip.empty?
    end
  end
end
