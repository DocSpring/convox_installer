# frozen_string_literal: true

require 'open3'
require 'shellwords'

module ConvoxInstaller
  # Runs external commands (convox, terraform, aws). Commands are argument arrays, never
  # shell strings, so values with spaces or quotes can't break them, and the logged form of
  # every command is masked. Specs replace the executor, so no real command runs in tests.
  class Shell
    Result = Struct.new(:stdout, :stderr, :exit_code, keyword_init: true) do
      def success? = exit_code.zero?
    end

    # The real executor. Specs set Shell.executor to a double.
    class SystemExecutor
      def capture(env, argv, stdin_data:, chdir:)
        options = { stdin_data: stdin_data }
        options[:chdir] = chdir if chdir
        stdout, stderr, status = Open3.capture3(env, *argv, **options)
        [stdout, stderr, status.exitstatus || 1]
      end

      # Streams combined stdout and stderr line by line to the block.
      def stream(env, argv, stdin_data:, chdir:, &block)
        options = {}
        options[:chdir] = chdir if chdir
        Open3.popen2e(env, *argv, **options) do |stdin, output, wait|
          stdin.write(stdin_data) if stdin_data
          stdin.close
          output.each_line(&block)
          wait.value.exitstatus || 1
        end
      end
    end

    class << self
      attr_writer :executor

      def executor
        @executor ||= SystemExecutor.new
      end
    end

    attr_reader :reporter, :masker

    def initialize(reporter:, masker:, executor: nil)
      @reporter = reporter
      @masker = masker
      @executor = executor
    end

    def executor
      @executor || self.class.executor
    end

    # Runs a command and returns its output. stdin is closed (or receives stdin_data), so a
    # command never waits for input.
    def capture(argv, env: {}, stdin_data: '', chdir: nil)
      argv = normalize(argv)
      reporter.logger.debug("+ #{display(argv)}#{"   (in #{chdir})" if chdir}")
      stdout, stderr, code = executor.capture(stringify_env(env), argv, stdin_data: stdin_data, chdir: chdir)
      Result.new(stdout: stdout.to_s, stderr: stderr.to_s, exit_code: code)
    end

    # Runs a command and shows its output as it runs (on stderr in --json mode).
    def stream(argv, env: {}, stdin_data: nil, chdir: nil)
      argv = normalize(argv)
      reporter.logger.info("+ #{display(argv)}")
      io = reporter.human_io
      code = executor.stream(stringify_env(env), argv, stdin_data: stdin_data, chdir: chdir) do |line|
        io.write(masker.mask(line))
        io.flush
      end
      Result.new(stdout: '', stderr: '', exit_code: code)
    end

    # The command as text for logs: secret KEY=value arguments and known secrets masked.
    def display(argv)
      words = normalize(argv).map do |arg|
        key, value = arg.split('=', 2)
        arg = "#{key}=#{Masker::MASK}" if value && key.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/) && Masker.secret_key?(key)
        arg.match?(%r{\A[A-Za-z0-9_@%+=:,./\[\]-]+\z}) ? arg : Shellwords.escape(arg)
      end
      masker.mask(words.join(' '))
    end

    # Finds an executable on PATH without running a subprocess.
    def which(command)
      return command if command.include?(File::SEPARATOR) && File.executable?(command)

      ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).each do |dir|
        path = File.join(dir, command)
        return path if File.file?(path) && File.executable?(path)
      end
      nil
    end

    private

    def normalize(argv)
      argv = Shellwords.split(argv) if argv.is_a?(String)
      argv.map(&:to_s)
    end

    def stringify_env(env)
      env.to_h { |k, v| [k.to_s, v&.to_s] }
    end
  end
end
