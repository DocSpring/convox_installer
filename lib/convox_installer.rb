# frozen_string_literal: true

require 'English'
require 'json'
require 'logger'
require 'convox_installer/version'
require 'convox_installer/errors'
require 'convox_installer/masker'
require 'convox_installer/platform'
require 'convox_installer/settings'
require 'convox_installer/options'
require 'convox_installer/reporter'
require 'convox_installer/shell'
require 'convox_installer/runner'
require 'convox_installer/context'
require 'convox_installer/config'
require 'convox_installer/aws_session'
require 'convox_installer/requirements'
require 'convox'

# The DSL for install scripts:
#
#   require 'convox_installer'
#   include ConvoxInstaller
#
#   @prompts = ConvoxInstaller::Config::DEFAULT_PROMPTS + [...]
#   ensure_requirements!
#   config = prompt_for_config
#   install_convox
#   ...
#
# The script's command line is parsed the first time a DSL method runs (see
# ConvoxInstaller::Options). When the script ends, the installer prints the final result
# (a JSON event with --json) and exits with a code that says how it went.
module ConvoxInstaller
  class << self
    # Set when a script's run has started, so the result is printed once at exit.
    attr_accessor :exit_handler_installed

    # Called once per process. In --json mode, stdout carries only events: anything else
    # the script or a subprocess prints to stdout goes to stderr.
    def start_run(context)
      return if exit_handler_installed

      self.exit_handler_installed = true
      at_exit do
        code = context.runner.finish($ERROR_INFO)
        $stdout.flush
        $stderr.flush
        # Known errors were already explained, so skip Ruby's backtrace (exit! skips it).
        # Unexpected errors keep their backtrace.
        exit!(code) if $ERROR_INFO.is_a?(Error) || $ERROR_INFO.is_a?(Interrupt)
        exit(code)
      end
    end

    def json_streams
      event_io = $stdout.dup
      event_io.sync = true
      $stdout.reopen($stderr)
      event_io
    end
  end

  def installer_context
    @installer_context ||= begin
      argv = @argv || ARGV
      prompts = @prompts || Config::DEFAULT_PROMPTS
      titles = prompts.select { |p| p[:key] }.to_h { |p| [p[:key].to_sym, p[:title] || p[:key].to_s] }
      options = Options.parse(argv, settings: titles)
      if options.help? || options.version?
        puts(options.version? ? VERSION : options.help_text)
        $stdout.flush
        exit!(0)
      end
      event_io = options.json? ? ConvoxInstaller.json_streams : $stdout
      context = Context.new(options: options, log_level: @log_level, event_io: event_io)
      context.reporter.event('start', version: VERSION, command: options.command.to_s, dry_run: options.dry_run?)
      ConvoxInstaller.start_run(context)
      context
    rescue UsageError => e
      if argv.include?('--json')
        error = { type: e.type, message: e.message, next_step: e.next_step }
        puts JSON.generate(event: 'result', status: 'failed', exit_code: e.exit_code, error: error)
      end
      warn "#{e.message}\n#{e.next_step}"
      $stdout.flush
      exit!(e.exit_code)
    end
  end

  def client
    @client ||= Convox::Client.new(
      context: installer_context,
      config: config.config,
      aws_session: aws_session,
      on_config_change: lambda { |key, value|
        config.set(key, value, :generated)
        config.save_config_to_file
      }
    )
  end

  def config
    @config ||= Config.new(context: installer_context, prompts: @prompts || Config::DEFAULT_PROMPTS)
  end

  def requirements
    @requirements ||= Requirements.new(context: installer_context, terraform_binary: config[:terraform_binary])
  end

  def aws_session
    @aws_session ||= AwsSession.new(context: installer_context, config: config.config)
  end

  def ensure_requirements!
    installer_context.runner.step('requirements', 'Check for convox, aws and terraform') do
      requirements.ensure_requirements!
    end
    true
  end

  # Loads the settings, prompts for missing ones (or fails with the list in non-interactive
  # runs), checks the AWS credentials, shows a summary and asks to start. Returns the
  # settings hash.
  def prompt_for_config
    installer_context.runner.step('config', 'Load the settings') do |step|
      config.prompt_for_config(confirm: !installer_context.dry_run?, summary: method(:aws_summary_lines))
      step.info(file: config.path)
    end
    # Remember the account, so a later run can't install into a different one by mistake.
    config[:aws_account_id] = aws_session.identity[:account] unless config[:aws_account_id]
    config.config
  end

  # A custom step for your own script. In install the block runs unless `check` returns
  # true. In plan and status the block doesn't run: the step is reported as done when
  # `check` returns true and as pending otherwise.
  #
  # With plan_aware: true the block also runs in plan and status, and must call
  # `s.plan!(action: '...')` before it changes anything (it can call `s.skip!` when there is
  # nothing to do). The block gets that handle as its argument.
  def step(name, description = nil, check: nil, plan_aware: false, &)
    installer_context.runner.step(name, description, check: check, run_in_dry_run: plan_aware, &)
  end

  # Adds a value to the final result (secrets are masked).
  def result_output(key, value)
    installer_context.runner.add_output(key, value)
  end

  # :install, :plan or :status.
  def installer_command
    installer_context.command
  end

  # True in plan and status, where nothing may change.
  def dry_run?
    installer_context.dry_run?
  end

  # Environment for your own aws commands: the same credentials and region the installer uses.
  def aws_env
    aws_session.env
  end

  def aws_identity
    aws_session.identity
  end

  def logger
    installer_context.logger
  end

  %w[
    backup_convox_host_and_rack
    install_convox
    validate_convox_rack_and_write_current!
    validate_convox_rack_api!
    convox_rack_data
    create_convox_app!
    set_default_app_for_directory!
    add_s3_bucket
    add_rds_database
    add_elasticache_cluster
    apply_terraform_update!
    terraform_state
    terraform_outputs
    s3_bucket_details
    elasticache_details
    rds_details
    add_docker_registry!
    default_service_domain_name
    run_convox_command!
    capture_convox_command!
    rack_already_installed?
    rack_dir
    convox_env_vars
    set_convox_env!
    convox_processes
    convox_api_get
  ].each do |method|
    define_method(method) do |*args, **kwargs|
      client.send(method, *args, **kwargs)
    end
  end

  private

  def aws_summary_lines(_config)
    aws_session.reset!
    aws_session.verify_account!(config[:aws_account_id])
    aws_session.summary_lines
  end
end
