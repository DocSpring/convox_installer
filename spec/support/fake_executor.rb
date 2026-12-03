# frozen_string_literal: true

# Raises if anything tries to run a real command.
class RefusingExecutor
  def capture(_env, argv, **)
    raise "A spec tried to run a real command: #{argv.join(' ')}"
  end

  def stream(_env, argv, **)
    raise "A spec tried to run a real command: #{argv.join(' ')}"
  end
end

# Plays back canned results for commands, matched by prefix, and records every call.
#
#   executor.on('convox', 'api', 'get', '/apps') { |call| [JSON.generate([]), '', 0] }
#
# A handler gets a Call and returns [stdout, stderr, exit_code], or a String (stdout,
# exit 0), or an Integer (exit code). Unmatched commands raise.
class FakeExecutor
  Call = Struct.new(:argv, :env, :stdin_data, :chdir, :mode, keyword_init: true) do
    def to_s = argv.join(' ')
  end

  attr_reader :calls

  def initialize
    @handlers = []
    @calls = []
  end

  def on(*prefix, &handler)
    @handlers.unshift([prefix.map(&:to_s), handler])
    self
  end

  def capture(env, argv, stdin_data:, chdir:)
    call = record(env, argv, stdin_data, chdir, :capture)
    normalize(dispatch(call))
  end

  def stream(env, argv, stdin_data:, chdir:, &)
    call = record(env, argv, stdin_data, chdir, :stream)
    stdout, stderr, code = normalize(dispatch(call))
    "#{stdout}#{stderr}".each_line(&)
    code
  end

  def commands
    calls.map(&:to_s)
  end

  def calls_matching(*prefix)
    calls.select { |call| call.argv.first(prefix.length) == prefix.map(&:to_s) }
  end

  private

  def record(env, argv, stdin_data, chdir, mode)
    call = Call.new(argv: argv, env: env, stdin_data: stdin_data, chdir: chdir, mode: mode)
    calls << call
    call
  end

  def dispatch(call)
    _prefix, handler = @handlers.find { |prefix, _| call.argv.first(prefix.length) == prefix }
    raise "Unexpected command in spec: #{call}" unless handler

    handler.call(call)
  end

  def normalize(result)
    case result
    when Array then result
    when String then [result, '', 0]
    when Integer then ['', '', result]
    when nil then ['', '', 0]
    else raise "Bad fake result: #{result.inspect}"
    end
  end
end
