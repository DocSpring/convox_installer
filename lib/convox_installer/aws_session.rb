# frozen_string_literal: true

require 'json'
require 'time'

module ConvoxInstaller
  # AWS credentials and identity.
  #
  # By default the installer uses the AWS CLI's credential chain: AWS_PROFILE (SSO, assumed
  # roles, credential_process), environment variables, then instance or container roles.
  # The Convox CLI insists on AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY in its environment,
  # so the installer resolves the chain with `aws configure export-credentials` and passes
  # the resulting (usually temporary) credentials to every convox, terraform and aws command
  # it runs. Explicit keys in the settings (the 3.x way) are still used when present.
  class AwsSession
    # Refresh exported credentials this long before they expire.
    REFRESH_MARGIN = 10 * 60

    attr_reader :context, :config

    def initialize(context:, config:)
      @context = context
      @config = config
    end

    def region
      config[:aws_region]
    end

    def explicit_keys?
      present?(config[:aws_access_key_id]) && present?(config[:aws_secret_access_key])
    end

    def credential_source
      return 'access keys from the settings (aws_access_key_id)' if explicit_keys?

      profile = present?(config[:aws_profile]) ? "profile #{config[:aws_profile]}" : 'default chain'
      "AWS CLI credential chain (#{profile})"
    end

    # Forget the identity and exported credentials (after the settings change).
    def reset!
      @identity = nil
      @exported = nil
      @expires_at = nil
    end

    # Environment for convox, terraform and aws commands.
    def env
      base_env.merge(credentials_env)
    end

    def identity
      @identity ||= begin
        result = context.shell.capture(%w[aws sts get-caller-identity --output json], env: env)
        unless result.success?
          raise PreconditionFailed.new(
            "AWS rejected the credentials (aws sts get-caller-identity failed): #{result.stderr.strip}",
            next_step: credentials_next_step
          )
        end
        data = JSON.parse(result.stdout)
        { account: data.fetch('Account'), arn: data.fetch('Arn'), user_id: data['UserId'] }
      end
    end

    def verify_account!(expected)
      return if expected.nil? || expected.to_s.strip.empty?
      return if identity[:account] == expected.to_s

      raise PreconditionFailed.new(
        "These AWS credentials belong to account #{identity[:account]} (#{identity[:arn]}), " \
        "but this installation uses account #{expected} (aws_account_id).",
        next_step: 'Switch to credentials for the right account (for example set AWS_PROFILE), ' \
                   'or change aws_account_id if you really mean to use another account.'
      )
    end

    # Rows for the configuration summary.
    def summary_lines
      [
        ['AWS Account', identity[:account]],
        ['AWS Principal', identity[:arn]],
        ['AWS Credentials', credential_source]
      ]
    end

    private

    def base_env
      env = {}
      if present?(region)
        env['AWS_REGION'] = region
        env['AWS_DEFAULT_REGION'] = region
      end
      env['AWS_PROFILE'] = config[:aws_profile] if present?(config[:aws_profile])
      env
    end

    def credentials_env
      return explicit_env if explicit_keys?

      exported_env
    end

    def explicit_env
      {
        'AWS_ACCESS_KEY_ID' => config[:aws_access_key_id],
        'AWS_SECRET_ACCESS_KEY' => config[:aws_secret_access_key],
        # nil unsets a session token left in the shell from other credentials.
        'AWS_SESSION_TOKEN' => present?(config[:aws_session_token]) ? config[:aws_session_token] : nil
      }
    end

    def exported_env
      return @exported if @exported && !expiring?

      result = context.shell.capture(%w[aws configure export-credentials --format process], env: base_env)
      unless result.success?
        raise PreconditionFailed.new(
          "No usable AWS credentials found: #{result.stderr.strip}",
          next_step: credentials_next_step
        )
      end

      data = JSON.parse(result.stdout)
      @expires_at = data['Expiration'] ? Time.parse(data['Expiration']) : nil
      context.masker.add(data['SecretAccessKey']).add(data['SessionToken'])
      @exported = {
        'AWS_ACCESS_KEY_ID' => data.fetch('AccessKeyId'),
        'AWS_SECRET_ACCESS_KEY' => data.fetch('SecretAccessKey'),
        'AWS_SESSION_TOKEN' => data['SessionToken']
      }
    end

    def expiring?
      @expires_at && @expires_at - Time.now < REFRESH_MARGIN
    end

    def credentials_next_step
      profile = present?(config[:aws_profile]) ? " --profile #{config[:aws_profile]}" : ''
      "Sign in with the AWS CLI (for example `aws sso login#{profile}` or `aws configure`), " \
        "check it with `aws sts get-caller-identity#{profile}`, then run the same command again."
    end

    def present?(value)
      !value.nil? && !value.to_s.strip.empty?
    end
  end
end
