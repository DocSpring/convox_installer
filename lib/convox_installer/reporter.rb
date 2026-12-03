# frozen_string_literal: true

require 'json'
require 'logger'
require 'time'

module ConvoxInstaller
  # Human logs and machine-readable events.
  #
  # Without --json, logs go to stdout as they did in 3.x and no events are printed.
  # With --json, every event is one JSON object on its own line on stdout, and logs go
  # to stderr. Everything passes through the Masker first.
  class Reporter
    attr_reader :logger, :human_io, :masker

    def initialize(masker:, json: false, event_io: $stdout, human_io: nil, log_level: Logger::INFO)
      @masker = masker
      @json = json
      @event_io = event_io
      @human_io = human_io || (json ? $stderr : $stdout)
      @logger = Logger.new(@human_io)
      @logger.level = log_level
      @logger.formatter = method(:format_log)
    end

    def json? = @json

    def event(type, **data)
      return unless json?

      payload = { event: type.to_s, time: Time.now.utc.iso8601 }.merge(data).compact
      @event_io.puts(JSON.generate(masker.mask_data(payload)))
      @event_io.flush
    end

    # Text for people (the config summary, step headings). Not an event.
    def say(text = '')
      @human_io.puts(masker.mask(text.to_s))
      @human_io.flush
    end

    private

    def format_log(severity, _time, _progname, message)
      text = masker.mask(message.is_a?(String) ? message : message.inspect)
      prefix = %w[INFO ANY].include?(severity) ? '' : "#{severity}: "
      "#{prefix}#{text}\n"
    end
  end
end
