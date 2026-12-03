# frozen_string_literal: true

module SpecHelpers
  def build_context(command: :install, json: true, assume_yes: true, settings: {}, executor: nil,
                    config_path: nil, log_level: Logger::DEBUG)
    options = ConvoxInstaller::Options.new(command: command, json: json, assume_yes: assume_yes,
                                           settings: settings, config_path: config_path, env: {})
    ConvoxInstaller::Context.new(options: options, log_level: log_level, event_io: StringIO.new,
                                 human_io: StringIO.new, executor: executor)
  end

  def events(context)
    io = context.reporter.instance_variable_get(:@event_io)
    io.string.lines.map { |line| JSON.parse(line) }
  end

  def human_output(context)
    context.reporter.human_io.string
  end

  # Credentials as `aws configure export-credentials --format process` prints them.
  def stub_aws(executor, account: '123456789012', arn: 'arn:aws:sts::123456789012:assumed-role/Admin/me')
    executor.on('aws', 'configure', 'export-credentials') do
      JSON.generate(Version: 1, AccessKeyId: 'ASIAEXAMPLE', SecretAccessKey: 'exported-secret-key-value',
                    SessionToken: 'exported-session-token-value', Expiration: (Time.now + 3600).utc.iso8601)
    end
    executor.on('aws', 'sts', 'get-caller-identity') do
      JSON.generate(Account: account, Arn: arn, UserId: 'AROAEXAMPLE:me')
    end
    executor.on('aws', '--version') { 'aws-cli/2.31.0 Python/3.13.0 Linux/6.8 exe/x86_64' }
  end
end
