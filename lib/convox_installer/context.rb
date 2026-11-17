# frozen_string_literal: true

require 'logger'

module ConvoxInstaller
  # What one run of an install script shares: the parsed command line, logging and events,
  # secret masking, the command runner and the step runner.
  class Context
    attr_reader :options, :reporter, :masker, :shell, :runner
    attr_accessor :config_file, :terraform_binary

    def initialize(options: nil, log_level: nil, event_io: $stdout, human_io: nil, executor: nil)
      @options = options || Options.new
      @masker = Masker.new
      @reporter = Reporter.new(
        masker: @masker,
        json: @options.json?,
        event_io: event_io,
        human_io: human_io,
        log_level: @options.log_level || log_level || Logger::INFO
      )
      @shell = Shell.new(reporter: @reporter, masker: @masker, executor: executor)
      @runner = Runner.new(self)
    end

    def logger = reporter.logger
    def command = options.command
    def dry_run? = options.dry_run?
    def json? = options.json?
    def assume_yes? = options.assume_yes?
  end
end
