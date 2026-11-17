# frozen_string_literal: true

require 'logger'
require 'optparse'

module ConvoxInstaller
  # Parses the install script's command line.
  #
  #   ruby install.rb [install|apply|plan|status] [--yes] [--json] [--config FILE]
  #                   [--set key=value]... [--<setting-name> value]...
  class Options
    COMMANDS = {
      'install' => :install,
      'apply' => :install,
      'plan' => :plan,
      'status' => :status
    }.freeze

    LOG_LEVELS = {
      'debug' => Logger::DEBUG,
      'info' => Logger::INFO,
      'warn' => Logger::WARN,
      'error' => Logger::ERROR
    }.freeze

    attr_reader :command, :settings, :config_path, :log_level

    # settings: setting key => title (the script's prompts); the gem's own settings are added.
    def self.parse(argv, settings: {}, env: ENV, program_name: $PROGRAM_NAME)
      new(env: env).tap { |o| o.parse!(argv, settings: settings, program_name: program_name) }
    end

    def initialize(command: :install, json: false, assume_yes: false, settings: {}, config_path: nil,
                   log_level: nil, env: ENV)
      @command = command
      @json = json
      @assume_yes = assume_yes
      @settings = settings.transform_keys(&:to_sym)
      @config_path = config_path
      @log_level = log_level
      @help = false
      @version = false
      @setting_titles = default_setting_titles
      apply_env(env)
    end

    def json? = @json
    def assume_yes? = @assume_yes
    def help? = @help
    def version? = @version
    def dry_run? = command != :install

    def parse!(argv, settings: {}, program_name: $PROGRAM_NAME)
      @setting_titles = settings.to_h { |k, v| [k.to_sym, v || k.to_s] }.merge(default_setting_titles) do |_k, a, _b|
        a
      end
      @parser = nil
      @program_name = File.basename(program_name.to_s)
      positional = parser.parse(argv.dup)
      parse_command(positional)
      self
    rescue OptionParser::ParseError => e
      raise UsageError.new(e.message, next_step: "Run `#{usage_command} --help` to see the options.")
    end

    def help_text
      [
        parser.help,
        '',
        'Every setting can also come from an environment variable, CONVOX_INSTALLER_<KEY> (for example',
        'CONVOX_INSTALLER_STACK_NAME), or from the config file. The script\'s prompts also read <KEY>',
        '(STACK_NAME), and a few settings read their usual names (AWS_REGION, AWS_PROFILE).',
        'Precedence: flags, then environment, then the config file, then defaults.',
        '',
        'Exit codes: 0 success, 1 unexpected error, 2 missing or invalid input, 3 precondition failed,',
        '4 step failed, 5 input ended at a prompt, 130 interrupted.'
      ].join("\n")
    end

    private

    def usage_command
      "ruby #{@program_name || 'install.rb'}"
    end

    def parser
      @parser ||= OptionParser.new do |opts|
        opts.banner = "Usage: #{usage_command} [install|apply|plan|status] [options]\n\n" \
                      "Commands:\n    " \
                      "install (default)  Set everything up. Re-run it to resume; finished steps are skipped.\n    " \
                      "apply              Same as install.\n    " \
                      "plan               Show which steps would make changes. Makes no changes.\n    " \
                      "status             Show what exists now. Makes no changes.\n\n" \
                      'Options:'
        opts.on('-y', '--yes', 'Never prompt; start without confirmation. Missing settings are an error.') do
          @assume_yes = true
        end
        opts.on('--non-interactive', 'Same as --yes.') { @assume_yes = true }
        opts.on('--json', 'Print one JSON event per line on stdout; human logs go to stderr.') { @json = true }
        opts.on('--config FILE', 'Config file (default: ./.installer_config.json).') { |f| @config_path = f }
        opts.on('--set KEY=VALUE', 'Set any setting. Repeatable.') { |pair| add_pair(pair) }
        opts.on('--log-level LEVEL', LOG_LEVELS.keys, "Log level: #{LOG_LEVELS.keys.join(', ')}.") do |level|
          @log_level = LOG_LEVELS.fetch(level)
        end
        opts.on('--debug', 'Same as --log-level debug.') { @log_level = Logger::DEBUG }
        opts.on('-h', '--help', 'Show this help.') { @help = true }
        opts.on('--version', 'Show the convox_installer version.') { @version = true }
        opts.separator ''
        opts.separator 'Settings:'
        @setting_titles.each do |key, title|
          opts.on("#{Settings.flag_name(key)} VALUE", title.to_s) { |value| @settings[key] = value }
        end
      end
    end

    def default_setting_titles
      Settings::KNOWN.to_h { |key, info| [key, info[:title]] }
    end

    def add_pair(pair)
      key, value = pair.split('=', 2)
      if key.to_s.strip.empty? || value.nil?
        raise OptionParser::InvalidArgument, "--set expects KEY=VALUE, got: #{pair}"
      end

      @settings[key.strip.tr('-', '_').to_sym] = value
    end

    def parse_command(positional)
      return if positional.empty?

      if positional.length > 1
        raise UsageError.new("Unexpected arguments: #{positional.join(' ')}",
                             next_step: "Run `#{usage_command} --help` to see the commands.")
      end

      name = positional.first
      @command = COMMANDS.fetch(name) do
        raise UsageError.new("Unknown command: #{name}. Commands: #{COMMANDS.keys.join(', ')}",
                             next_step: "Run `#{usage_command} --help` to see the commands.")
      end
    end

    def apply_env(env)
      @assume_yes = true if Settings.truthy?(env['CONVOX_INSTALLER_NON_INTERACTIVE'])
      # 3.x name for skipping the confirmation prompt.
      @assume_yes = true if Platform.present?(env['AUTOSTART_CONVOX_INSTALLATION'])
      @json = true if Settings.truthy?(env['CONVOX_INSTALLER_JSON'])
      @config_path ||= env['CONVOX_INSTALLER_CONFIG'] if Platform.present?(env['CONVOX_INSTALLER_CONFIG'])
    end
  end
end
