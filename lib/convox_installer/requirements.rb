# frozen_string_literal: true

require 'json'
require 'rubygems'

module ConvoxInstaller
  # Checks that convox (v3), the AWS CLI (v2) and terraform or OpenTofu (1.6+) are installed.
  class Requirements
    MINIMUM_TERRAFORM = Gem::Version.new('1.6.0')
    # `aws configure export-credentials` arrived in AWS CLI 2.9.
    MINIMUM_AWS_CLI = Gem::Version.new('2.9.0')

    attr_accessor :logger
    attr_reader :context

    def initialize(options = {})
      @context = options[:context] || Context.new(log_level: options[:log_level])
      @logger = context.logger
      @terraform_preference = options[:terraform_binary]
    end

    def ensure_requirements!
      logger.debug 'Checking for required commands...'

      missing = []
      missing << 'convox' unless command_present?('convox')
      missing << 'aws' unless command_present?('aws')
      terraform = terraform_binary
      missing << (@terraform_preference || 'terraform') unless terraform
      raise_missing!(missing) if missing.any?

      check_convox_version!
      check_aws_cli_version!
      check_terraform_version!(terraform)
      context.terraform_binary = terraform
      true
    end

    # terraform_binary setting (terraform, tofu or a path), otherwise terraform, otherwise tofu.
    def terraform_binary
      return find_command(@terraform_preference) if @terraform_preference

      find_command('terraform') || find_command('tofu')
    end

    def command_present?(command)
      path = find_command(command)
      if path
        logger.debug "=> Found #{command}: #{path}"
        return true
      end
      logger.debug "=> Could not find #{command}!"
      false
    end

    # Stubbed in tests
    def find_command(command)
      context.shell.which(command)
    end

    private

    def raise_missing!(missing)
      os = Platform.os
      hints = missing.map do |tool|
        hint_key = %w[tofu terraform].include?(File.basename(tool)) ? 'terraform' : tool
        hint_key = 'terraform' unless Platform::INSTALL_HINTS.key?(hint_key)
        "#{tool}: #{Platform.install_hint(hint_key, os: os)}"
      end
      raise PreconditionFailed.new(
        "This installer needs the convox, aws and terraform (or tofu) commands. Missing: #{missing.join(', ')}.",
        next_step: "Install them, then run the same command again. #{hints.join(' | ')}"
      )
    end

    def check_convox_version!
      client = Convox::Client.new(context: context)
      version = client.cli_version_string
      if version == 'dev'
        logger.warn 'The Convox CLI was built from source (version "dev"); assuming it is v3.'
        return
      end
      if client.convox_3_cli?
        logger.debug "=> Convox CLI is version 3.x.x (#{version})"
        return
      end

      raise PreconditionFailed.new(
        "This installer needs Convox CLI version 3.x.x. Your Convox CLI version is: #{version.inspect}",
        next_step: "Install the v3 CLI: #{Platform.install_hint('convox')} " \
                   '(https://docs.convox.com/installation/cli). ' \
                   'Convox v2 racks need convox_installer 1.0.9.'
      )
    end

    def check_aws_cli_version!
      result = context.shell.capture(%w[aws --version])
      text = "#{result.stdout} #{result.stderr}"
      version = text[%r{aws-cli/(\d+\.\d+\.\d+)}, 1]
      return if version && Gem::Version.new(version) >= MINIMUM_AWS_CLI

      raise PreconditionFailed.new(
        "This installer needs AWS CLI version #{MINIMUM_AWS_CLI} or later. Found: #{version || text.strip.inspect}",
        next_step: "Install AWS CLI v2: #{Platform.install_hint('aws')}"
      )
    end

    def check_terraform_version!(binary)
      result = context.shell.capture([binary, 'version', '-json'])
      version = parse_terraform_version(result)
      if version && Gem::Version.new(version) >= MINIMUM_TERRAFORM
        logger.debug "=> #{File.basename(binary)} version #{version}"
        return
      end

      raise PreconditionFailed.new(
        "This installer needs Terraform or OpenTofu #{MINIMUM_TERRAFORM} or later. " \
        "#{binary} reported: #{version || 'no version'}",
        next_step: "Upgrade: #{Platform.install_hint('terraform')}"
      )
    end

    def parse_terraform_version(result)
      begin
        version = JSON.parse(result.stdout)['terraform_version']
        return version if version
      rescue JSON::ParserError
        # Older releases have no -json flag; fall back to the text output.
      end
      "#{result.stdout} #{result.stderr}"[/v?(\d+\.\d+\.\d+)/, 1]
    end
  end
end
