# frozen_string_literal: true

module ConvoxInstaller
  # Keeps secrets out of logs, summaries and JSON events.
  class Masker
    MASK = '[hidden]'

    # Settings whose names match this are treated as secrets unless their prompt says
    # `secret: false`.
    SECRET_KEY_PATTERN = /password|secret|token|license|private_key|key_base|encryption_key|credential|api_key/i

    # Credentials embedded in URLs: postgres://user:pass@host, https://convox:token@api...
    URL_CREDENTIALS = %r{([a-z][a-z0-9+.-]*://[^:/@\s]*:)[^@/\s]+@}i

    # KEY=value arguments where KEY looks secret.
    SECRET_ASSIGNMENT = /
      \b([A-Za-z0-9_]*(?:PASSWORD|SECRET|TOKEN|LICENSE|KEY_BASE|ENCRYPTION_KEY|PRIVATE_KEY|API_KEY)[A-Za-z0-9_]*)
      =("[^"]*"|'[^']*'|\S+)
    /ix

    def self.secret_key?(key)
      key.to_s.match?(SECRET_KEY_PATTERN)
    end

    # How a secret appears in the configuration summary: masked, with the last four
    # characters of long values so a person can tell which key or licence they entered.
    def self.display(value)
      str = value.to_s
      return '' if str.empty?
      return '********' if str.length < 16

      "********#{str[-4..]}"
    end

    def initialize
      @secrets = Set.new
    end

    def add(value)
      str = value.to_s
      # Very short values would mask unrelated text ("1", "us").
      @secrets << str if str.length >= 6
      self
    end

    def mask(text)
      return text unless text.is_a?(String)

      result = text.dup
      @secrets.sort_by { |s| -s.length }.each { |secret| result = result.gsub(secret, MASK) }
      result = result.gsub(URL_CREDENTIALS) { "#{Regexp.last_match(1)}#{MASK}@" }
      result.gsub(SECRET_ASSIGNMENT) { "#{Regexp.last_match(1)}=#{MASK}" }
    end

    def mask_data(data)
      case data
      when Hash then data.to_h { |k, v| [k, mask_data(v)] }
      when Array then data.map { |v| mask_data(v) }
      when String then mask(data)
      else data
      end
    end
  end
end
