# frozen_string_literal: true

require 'highline'
require 'fileutils'
require 'json'
require 'securerandom'

module ConvoxInstaller
  # The installer's settings.
  #
  # Values come from, highest precedence first: command-line flags (--set key=value or
  # --<key> value), environment variables (CONVOX_INSTALLER_<KEY> or <KEY>), the config file
  # (./.installer_config.json), then the prompts' `value:` and `default:`. Interactive runs
  # prompt for anything still missing; non-interactive runs (--yes) fail with the list.
  #
  # Every value is saved to the config file (mode 0600) as soon as it is known, so a
  # re-run reuses generated names and passwords and resumes where it stopped.
  class Config
    CONFIG_FILE = File.expand_path('./.installer_config.json').freeze

    RACK_NAME = /\A[a-z][a-z0-9-]*\z/
    AWS_REGION = /\A[a-z]{2}(-[a-z]+)+-\d+\z/
    AWS_ACCOUNT_ID = /\A\d{12}\z/

    DEFAULT_PROMPTS = [
      {
        key: :stack_name,
        title: 'Convox Stack Name',
        prompt: 'Please enter a name for your Convox installation',
        default: 'convox'
      },
      {
        key: :aws_region,
        title: 'AWS Region',
        default: 'us-east-1'
      },
      {
        key: :instance_type,
        title: 'EC2 Instance Type',
        default: 't3.medium'
      },
      # Short random ID used to ensure that resources are always unique
      {
        key: :random_id,
        value: -> { SecureRandom.hex(4) },
        hidden: true
      }
    ].freeze

    attr_accessor :logger, :config, :prompts, :highline
    attr_reader :sources, :path, :context

    def initialize(options = {})
      @context = options[:context] || Context.new(log_level: options[:log_level])
      @logger = context.logger
      self.prompts = options[:prompts] || DEFAULT_PROMPTS
      @path = File.expand_path(options[:path] || context.options.config_path || CONFIG_FILE)
      context.config_file = @path
      @env = options[:env] || ENV
      @assume_yes = options.fetch(:assume_yes, context.assume_yes?)
      @interactive = options.fetch(:interactive) { !@assume_yes && $stdin.tty? }
      self.highline = options[:highline] || HighLine.new

      self.config = {}
      @sources = {}
      load_config_from_file
      load_config_from_env
      merge_values(options[:config] || {}, :option)
      merge_values(context.options.settings, :flag)
    end

    def interactive? = @interactive

    def [](key) = config[key.to_sym]

    def fetch(...) = config.fetch(...)

    def []=(key, value)
      set(key, value, :script)
      save_config_to_file
    end

    def config_keys
      (prompts.filter_map { |prompt| prompt[:key]&.to_sym } + Settings::KNOWN.keys).uniq
    end

    def prompt_for(key)
      prompts.find { |p| p[:key]&.to_sym == key.to_sym }
    end

    def secret?(key)
      prompt = prompt_for(key)
      return prompt[:secret] if prompt&.key?(:secret)

      known = Settings::KNOWN[key.to_sym]
      return known[:secret] if known&.key?(:secret)

      Masker.secret_key?(key)
    end

    # Fills in every setting, shows the summary and (when confirm is true) asks the person
    # to confirm. `summary` returns extra summary lines, such as the AWS account in use.
    def prompt_for_config(confirm: true, summary: nil)
      loop do
        collect_values
        extra = summary ? Array(summary.call(config)) : []
        show_config_summary(extra)
        report_config_event
        @completed_prompt = true
        break unless confirm

        highline.say 'Please double check all of these configuration details.'
        break if @assume_yes

        unless interactive?
          raise MissingInput.new(
            'The installer needs your confirmation before it starts, but this run is not interactive.',
            missing: ['confirmation'],
            next_step: 'Check the settings above, then run the same command with --yes.'
          )
        end

        break if highline.agree(
          'Would you like to start the Convox installation? ' \
          "(press 'n' to correct any settings)"
        )

        highline.say "\n"
      end

      config
    rescue EOFError
      raise Cancelled.new(
        'The input ended before the installer got an answer.',
        next_step: 'Run the script again in a terminal, or pass --yes with every setting for a non-interactive run.'
      )
    end

    def show_config_summary(extra_lines = [])
      highline.say "\n============================================"
      highline.say '                 SUMMARY'
      highline.say "============================================\n\n"

      rows = extra_lines.dup
      prompts.each do |prompt|
        next if !prompt[:key] || prompt[:hidden]

        key = prompt[:key].to_sym
        rows << [prompt[:title] || key.to_s, display_value(key)]
      end
      max = rows.map { |title, _| title.length }.max || 0

      rows.each do |title, value|
        highline.say "    #{"#{title}:".ljust(max + 3)} #{value}"
      end
      highline.say "\nWe've saved your configuration to: #{path}"
      highline.say 'If anything goes wrong during the installation, ' \
                   "you can restart the script to reload the config and continue.\n\n"
    end

    # Settings a non-interactive run would still need.
    def missing_keys
      prompts.filter_map do |prompt|
        key = prompt[:key]&.to_sym
        next unless key
        next if present?(config[key]) || prompt.key?(:value) || prompt.key?(:default)

        key
      end
    end

    # Sets a value (from the gem or the script) and saves the file.
    def set(key, value, source = :script)
      key = key.to_sym
      config[key] = value
      sources[key] = source
      context.masker.add(value) if secret?(key)
      value
    end

    def save_config_to_file
      FileUtils.mkdir_p(File.dirname(path))
      tmp = "#{path}.tmp-#{Process.pid}"
      File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |f|
        f.puts(JSON.pretty_generate(convox_installer_version: VERSION, config: persisted_config))
      end
      File.chmod(0o600, tmp)
      File.rename(tmp, path)
    end

    def self.config_file_exists?(path = CONFIG_FILE)
      File.exist?(path)
    end

    def self.read_config_file(path = CONFIG_FILE)
      File.read(path)
    end

    def validation_error(key, value)
      key = key.to_sym
      prompt = prompt_for(key)
      validator = prompt && prompt[:validate]
      case validator
      when Regexp then return "must match #{validator.inspect}" unless value.to_s.match?(validator)
      when Proc
        result = validator.call(value)
        return result if result.is_a?(String)
        return 'is not valid' unless result
      end
      builtin_validation_error(key, value)
    end

    private

    def builtin_validation_error(key, value)
      case key
      when :stack_name
        return 'must be 26 characters or fewer' if value.to_s.length > 26

        unless value.to_s.match?(RACK_NAME)
          'must start with a lowercase letter and contain only lowercase letters, numbers and hyphens'
        end
      when :aws_region
        "doesn't look like an AWS region (e.g. us-east-1)" unless value.to_s.match?(AWS_REGION)
      when :aws_account_id
        'must be a 12-digit AWS account ID' unless value.to_s.match?(AWS_ACCOUNT_ID)
      end
    end

    def collect_values
      missing = []
      invalid = {}
      prompts.each do |prompt|
        if prompt[:section] && interactive?
          highline.say "\n#{prompt[:section]}"
          highline.say "============================================\n\n"
          highline.say "#{prompt[:info]}\n\n" if prompt[:info]
        end
        next unless prompt[:key]

        if interactive?
          ask_prompt(prompt)
        else
          fill_prompt(prompt, missing)
        end
        key = prompt[:key].to_sym
        error = present?(config[key]) ? validation_error(key, config[key]) : nil
        invalid[key] = error if error
      end
      raise_input_errors(missing, invalid)
    end

    def raise_input_errors(missing, invalid)
      return if missing.empty? && invalid.empty?

      parts = []
      parts << "Missing settings: #{missing.join(', ')}." if missing.any?
      invalid.each { |key, error| parts << "#{key} #{error}." }
      examples = (missing + invalid.keys).first(3).map do |key|
        "#{Settings.flag_name(key)} VALUE (or #{env_names(key).first(2).last}=VALUE)"
      end
      raise MissingInput.new(
        parts.join(' '),
        missing: missing,
        invalid: invalid,
        next_step: "Set them with flags, environment variables or the config file (#{path}), " \
                   "for example: #{examples.join(', ')}."
      )
    end

    # Non-interactive: generated values and defaults are used; anything else must be given.
    def fill_prompt(prompt, missing)
      key = prompt[:key].to_sym
      return if present?(config[key])

      if prompt.key?(:value)
        set(key, resolve(prompt[:value]), :generated)
      elsif prompt.key?(:default)
        set(key, resolve(prompt[:default]), :default)
      else
        missing << key
        return
      end
      save_config_to_file
    end

    def ask_prompt(prompt)
      key = prompt[:key].to_sym
      title = prompt[:title] || key

      # The first time through, keep values we already have. After the person says "no" at
      # the confirmation, ask again for everything, with the current values as defaults.
      if present?(config[key]) && !@completed_prompt && !validation_error(key, config[key])
        logger.debug "Found existing config for #{key} => #{config[key]}"
        return
      end

      # Used when we want to force a default value and not prompt the user.
      # (e.g. securely generated passwords)
      if prompt.key?(:value)
        return if present?(config[key])

        set(key, resolve(prompt[:value]), :generated)
        save_config_to_file
        return
      end

      prompt_string = prompt[:prompt] || "Please enter your #{title}: "
      answer = highline.ask(prompt_string) do |q|
        if @completed_prompt && present?(config[key])
          q.default = config[key]
        elsif prompt.key?(:default)
          q.default = resolve(prompt[:default])
        end
        q.echo = '*' if secret?(key) && terminal_input?
        q.validate = ->(input) { present?(input) && !validation_error(key, input) }
        q.responses[:not_valid] = "#{title} #{validation_error(key, '') || 'is required'}."
      end
      set(key, answer.to_s, :prompt)
      save_config_to_file
    end

    # Masked typing needs a real terminal.
    def terminal_input?
      io = highline.respond_to?(:input) ? highline.input : nil
      io.respond_to?(:tty?) && io.tty?
    end

    def resolve(value)
      return value unless value.is_a?(Proc)

      value.arity.zero? ? value.call : value.call(config)
    end

    def display_value(key)
      value = config[key]
      return '' unless present?(value)
      return Masker.display(value) if secret?(key)

      value.is_a?(String) ? value : JSON.generate(value)
    end

    def report_config_event
      visible = prompts.reject { |p| p[:hidden] || !p[:key] }.map { |p| p[:key].to_sym }
      visible += Settings::KNOWN.keys.select { |k| present?(config[k]) && !prompt_for(k)&.dig(:hidden) }
      settings = visible.uniq.to_h do |key|
        value = config[key]
        [key, secret?(key) && present?(value) ? Masker::MASK : value]
      end
      context.reporter.event('config', file: path, settings: settings,
                                       sources: sources.slice(*visible).transform_values(&:to_s))
    end

    def load_config_from_file
      return unless Config.config_file_exists?(path)

      logger.debug "Loading saved config from #{path}..."
      data = JSON.parse(Config.read_config_file(path))
      merge_values(data.fetch('config', {}), :file)
    rescue JSON::ParserError => e
      raise PreconditionFailed.new(
        "The config file #{path} is not valid JSON: #{e.message}",
        next_step: 'Fix or delete the file, then run the same command again.'
      )
    end

    def load_config_from_env
      config_keys.each do |key|
        name = env_names(key).find { |n| present?(@env[n]) }
        next unless name

        logger.debug "Found value for #{key} in env var: #{name}"
        merge_values({ key => @env[name] }, :"env:#{name}")
      end
    end

    def merge_values(values, source)
      values.each do |key, value|
        next if value.nil?

        set(key, value, source)
      end
    end

    # AWS credentials passed in the environment or on the command line stay out of the
    # file: they belong to the credential chain.
    def persisted_config
      config.reject do |key, _|
        !Settings.persist?(key) && sources[key].to_s.start_with?('env:', 'flag')
      end
    end

    def env_names(key)
      Settings.env_names(key, plain: !prompt_for(key).nil?)
    end

    def present?(value)
      case value
      when nil then false
      when String then !value.strip.empty?
      when Hash, Array then !value.empty?
      else true
      end
    end
  end
end
