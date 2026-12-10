# frozen_string_literal: true

require 'erb'
require 'fileutils'
require 'json'
require 'logger'
require 'rubygems'
require 'securerandom'
require 'shellwords'
require 'tmpdir'
require 'uri'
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
require 'convox_installer/aws_session'

module Convox
  # Wraps the convox, terraform and aws commands an installation needs. Every public method
  # that changes something is a named step (see ConvoxInstaller::Runner): it checks first,
  # changes only what is missing, and reports what it would do in `plan` and `status`.
  class Client
    TEMPLATE_DIR = File.expand_path('../../terraform', __dir__)

    # us-east-1c has often lacked EKS capacity ("Cannot create cluster ... because
    # us-east-1c, the targeted availability zone, does not currently have sufficient
    # capacity"), so it is left out unless availability_zones is set.
    US_EAST_1_ZONES = 'us-east-1a,us-east-1b,us-east-1d,us-east-1e,us-east-1f'

    # Kept for scripts that read them. They are fixed when the gem loads; the client
    # itself reads the directory at call time, so CONVOX_CONFIG set later still works.
    CONVOX_CONFIG_DIR = ConvoxInstaller::Platform.convox_config_dir.freeze
    CURRENT_FILE = File.join(CONVOX_CONFIG_DIR, 'current').freeze

    # Renders a .tf.erb template. Templates call v(:name) for raw values and s(:name) for
    # values as quoted HCL strings.
    class TemplateContext
      def initialize(vars)
        @vars = vars
      end

      def v(key) = @vars.fetch(key)

      def s(key) = hcl_string(v(key))

      def hcl_string(value)
        JSON.generate(value.to_s).gsub('${', '$${').gsub('%{', '%%{')
      end

      def render(template)
        ERB.new(template, trim_mode: '-').result(binding)
      end
    end

    attr_accessor :logger, :config
    attr_reader :context

    def initialize(options = {})
      @context = options[:context] || ConvoxInstaller::Context.new(log_level: options[:log_level])
      @logger = context.logger
      @config = options[:config] || {}
      @aws_session = options[:aws_session]
      @on_config_change = options[:on_config_change]
    end

    def aws_session
      @aws_session ||= ConvoxInstaller::AwsSession.new(context: context, config: config)
    end

    def convox_config_dir
      ConvoxInstaller::Platform.convox_config_dir
    end

    def current_file
      File.join(convox_config_dir, 'current')
    end

    # ---- Convox CLI version ----------------------------------------------------------

    def cli_version_string
      return @cli_version_string if defined?(@cli_version_string)

      result = shell.capture(%w[convox --version])
      @cli_version_string = result.success? ? result.stdout.strip : nil
    end

    def cli_version
      return unless cli_version_string&.match?(/\A\d+\.\d+\.\d+/)

      Gem::Version.new(cli_version_string[/\A\d+\.\d+\.\d+[0-9A-Za-z.]*/])
    end

    def convox_3_cli?
      version = cli_version
      return false unless version

      version >= Gem::Version.new('3.0.0') && version < Gem::Version.new('4.0.0')
    end

    # ---- Rack ------------------------------------------------------------------------

    # The Convox CLI keeps each rack's Terraform configuration and state in its own
    # directory: <convox config dir>/racks/<stack_name>.
    def rack_dir
      File.join(convox_config_dir, 'racks', config.fetch(:stack_name))
    end

    # :missing (no rack directory), :broken (a directory without main.tf),
    # :incomplete (an install started but the rack has no API endpoint yet), or :installed.
    def rack_install_state
      return :missing unless File.directory?(rack_dir)
      return :broken unless File.exist?(File.join(rack_dir, 'main.tf'))

      api = terraform_outputs.dig('api', 'value')
      api.to_s.strip.empty? ? :incomplete : :installed
    end

    def rack_already_installed?
      require_config(%i[aws_region stack_name])
      rack_install_state == :installed
    end

    # Moves the CLI's current-rack setting aside before a new install, so the new rack
    # becomes the current one. The old setting is kept as current.bak. Does nothing when the
    # rack is already installed, so a re-run keeps the current rack.
    def backup_convox_host_and_rack
      return if context.dry_run?

      path = current_file
      return unless File.exist?(path)
      return if present?(config[:stack_name]) && rack_install_state == :installed

      bak_file = "#{path}.bak"
      logger.info "Moving existing #{path} to #{bak_file}..."
      FileUtils.mv(path, bak_file)
    end

    def install_convox
      require_config(%i[aws_region stack_name])
      stack_name = config.fetch(:stack_name)

      runner.step('convox_rack', "Install the Convox rack #{stack_name}") do |step|
        step.info(rack_dir: rack_dir)
        case rack_install_state
        when :installed
          logger.info "There is already a Convox rack named #{stack_name}. Using this rack."
          logger.debug "If you need to start over, run: convox rack uninstall #{stack_name} " \
                       "(with the same AWS credentials). If that fails, delete #{rack_dir}."
          step.skip!('the rack is already installed')
        when :broken
          raise ConvoxInstaller::PreconditionFailed.new(
            "#{rack_dir} exists but has no main.tf, so the rack can't be installed or resumed.",
            next_step: "Make sure nothing else uses this rack name, delete #{rack_dir}, " \
                       'then run the same command again.'
          )
        when :incomplete
          step.plan!(action: 'resume', state: 'incomplete',
                     reason: 'the rack directory exists but the rack has no API endpoint yet')
          logger.info "Resuming the unfinished install of #{stack_name} (terraform init and apply in #{rack_dir})..."
          resume_rack_install
        else
          require_config(%i[instance_type])
          argv = rack_install_command
          step.plan!(action: 'create', command: shell.display(argv))
          logger.info "Installing Convox (#{stack_name})..."
          run!(argv, env: convox_env,
                     next_step: 'Run the same command again to resume the install. If it keeps failing, ' \
                                "`convox rack uninstall #{stack_name}` removes what was created.")
        end
        reset_terraform_cache!
        next if rack_install_state == :installed

        raise ConvoxInstaller::StepFailed.new(
          "The install of #{stack_name} finished, but the rack has no API endpoint in its Terraform outputs.",
          next_step: 'Run the same command again to resume the install.'
        )
      end
      true
    end

    # Tells the Convox CLI to use this rack when no --rack flag is given.
    def validate_convox_rack_and_write_current!
      require_config(%i[aws_region stack_name])
      stack_name = config.fetch(:stack_name)

      runner.step('convox_current_rack', "Select #{stack_name} as the current Convox rack") do |step|
        unless rack_install_state == :installed
          step.plan!(action: 'update', state: 'unknown', reason: 'the rack is not installed yet')
          raise ConvoxInstaller::PreconditionFailed.new(
            "Could not find rack terraform directory at: #{rack_dir}",
            next_step: 'Run install_convox first.'
          )
        end
        step.skip!("#{stack_name} is already the current rack") if current_rack_name == stack_name
        step.plan!(action: 'update', state: 'outdated')
        run!(['convox', 'switch', stack_name], env: convox_env)
      end
      stack_name
    end

    def write_current(rack_name)
      run!(['convox', 'switch', rack_name], env: convox_env)
    end

    def validate_convox_rack_api!
      require_config(%i[stack_name])
      runner.step('convox_rack_api', 'Check the rack API') do |step|
        if context.dry_run?
          unless rack_install_state == :installed
            step.plan!(action: 'check', state: 'unknown', reason: 'the rack is not installed yet')
          end
          begin
            convox_rack_data(wait: false)
          rescue ConvoxInstaller::StepFailed => e
            step.plan!(action: 'check', state: 'unknown', reason: e.message)
          end
        end

        logger.debug 'Validating that convox rack has the correct attributes...'
        # Convox 3 racks no longer return info about region or type. (These are blank strings.)
        { 'provider' => 'aws', 'name' => config.fetch(:stack_name) }.each do |key, expected|
          actual = convox_rack_data[key]
          next if actual == expected

          raise ConvoxInstaller::PreconditionFailed.new(
            "Convox data did not match! Expected #{key} to be '#{expected}', but was: '#{actual}'",
            next_step: 'Check that stack_name is the rack you meant (convox racks lists them).'
          )
        end
        step.info(version: convox_rack_data['version'])
        logger.debug '=> Convox rack has the correct attributes.'
      end
      true
    end

    # The rack's /system API response. Waits for the API to answer after an install.
    def convox_rack_data(wait: !context.dry_run?)
      @convox_rack_data ||= begin
        logger.debug 'Fetching convox rack attributes...'
        timeout = Integer(config[:convox_api_timeout] || 360)
        started = Time.now
        loop do
          result = shell.capture(convox_argv('api', 'get', '/system'), env: convox_env)
          break JSON.parse(result.stdout) if result.success?

          if !wait || Time.now - started > timeout
            raise ConvoxInstaller::StepFailed.new(
              "Could not connect to Convox rack API! #{result.stderr.strip}",
              next_step: 'Check the rack with `convox rack --rack ' \
                         "#{config.fetch(:stack_name)}`, then run the same command again."
            )
          end

          logger.info 'Waiting for Convox rack API to be ready... (can take a few minutes)'
          pause(5)
        end
      end
    end

    # ---- App -------------------------------------------------------------------------

    def create_convox_app!
      require_config(%i[convox_app_name])
      app_name = config.fetch(:convox_app_name)

      runner.step('convox_app', "Create the #{app_name} app") do |step|
        plan_unless_rack_installed(step, 'create')
        step.skip!("#{app_name} already exists") if convox_app_exists?
        step.plan!(action: 'create')

        logger.info "Creating app: #{app_name}..."
        logger.info '=> Documentation: https://docs.convox.com/reference/cli/apps/'
        # `convox apps create` waits until the app is running.
        run!(convox_argv('apps', 'create', app_name), env: convox_env)

        retries = 0
        until convox_app_exists?
          if retries > 5
            raise ConvoxInstaller::StepFailed.new(
              "Something went wrong while creating the #{app_name} app!",
              next_step: 'Wait a few moments, then run the same command again.'
            )
          end
          logger.info "Waiting for #{app_name} to be ready..."
          pause(3)
          retries += 1
        end
        logger.info "=> #{app_name} app created!"
      end
      true
    end

    # Writes the app name to ./.convox/app, so convox commands run in this directory
    # don't need --app.
    def set_default_app_for_directory!
      require_config(%i[convox_app_name])
      app_name = config.fetch(:convox_app_name)
      path = File.expand_path('./.convox/app')

      runner.step('convox_app_directory', 'Set the default app in ./.convox/app') do |step|
        step.skip!("./.convox/app already says #{app_name}") if File.exist?(path) && File.read(path).strip == app_name
        step.plan!(action: File.exist?(path) ? 'update' : 'create')
        logger.info 'Setting default app in ./.convox/app...'
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "#{app_name}\n")
      end
      true
    end

    def convox_app_exists?
      require_config(%i[convox_app_name])
      app_name = config.fetch(:convox_app_name)

      logger.debug "Looking for existing #{app_name} app..."
      found = convox_api_get('/apps').any? { |app| app['name'] == app_name }
      logger.debug(found ? "=> Found #{app_name} app." : "=> Did not find #{app_name} app.")
      found
    end

    def add_docker_registry!
      require_config(%i[docker_registry_url docker_registry_username docker_registry_password])
      registry_url = config.fetch(:docker_registry_url)

      runner.step('docker_registry', "Add the Docker registry #{registry_url}") do |step|
        plan_unless_rack_installed(step, 'create')
        logger.debug 'Looking up existing Docker registries...'
        if convox_api_get('/registries').any? { |r| r['server'] == registry_url }
          step.skip!("#{registry_url} is already added")
        end
        step.plan!(action: 'create')

        logger.info "Adding Docker Registry: #{registry_url}..."
        logger.info '=> Documentation: https://docs.convox.com/configuration/private-registries/'
        run!(convox_argv('registries', 'add', registry_url,
                         config.fetch(:docker_registry_username), config.fetch(:docker_registry_password)),
             env: convox_env)
      end
      true
    end

    # The app's environment variables, read with `convox env`.
    def convox_env_vars
      require_config(%i[convox_app_name])
      result = shell.capture(convox_argv('env', '--app', config.fetch(:convox_app_name)), env: convox_env)
      unless result.success?
        raise ConvoxInstaller::StepFailed.new("convox env failed: #{result.stderr.strip}",
                                              next_step: 'Check that the app exists (convox apps).')
      end

      result.stdout.lines.filter_map do |line|
        key, value = line.chomp.split('=', 2)
        [key, value.to_s] unless key.to_s.strip.empty?
      end.to_h
    end

    # Sets environment variables that differ from the app's current ones, and returns the
    # names it changed. Values go to `convox env set` on stdin, not on the command line.
    def set_convox_env!(values = {}, promote: false, step_name: 'convox_env', **more_values)
      require_config(%i[convox_app_name])
      # Ruby 3 turns `set_convox_env!('KEY' => 'value')` into keywords; accept both forms.
      values = values.merge(more_values).to_h { |k, v| [k.to_s, v.to_s] }
      values.each { |key, value| context.masker.add(value) if ConvoxInstaller::Masker.secret_key?(key) }
      changed = []

      runner.step(step_name, 'Set the app environment variables') do |step|
        plan_unless_rack_installed(step, 'update')
        current = convox_env_vars
        changed = values.keys.reject { |key| current[key] == values[key] }.sort
        step.info(keys: changed)
        step.skip!('the environment is already up to date') if changed.empty?
        step.plan!(action: 'update', state: 'outdated')

        logger.info "Setting environment variables: #{changed.join(', ')}"
        multiline, simple = changed.partition { |key| values[key].include?("\n") }
        argv = convox_argv('env', 'set', '--app', config.fetch(:convox_app_name))
        argv << '--promote' if promote
        argv += multiline.map { |key| "#{key}=#{values[key]}" }
        run!(argv, env: convox_env, stdin_data: simple.map { |key| "#{key}=#{values[key]}\n" }.join)
      end
      changed
    end

    # The app's processes, from the rack API.
    def convox_processes
      require_config(%i[convox_app_name])
      convox_api_get("/apps/#{config.fetch(:convox_app_name)}/processes")
    end

    def convox_api_get(path)
      result = shell.capture(convox_argv('api', 'get', path), env: convox_env)
      unless result.success?
        raise ConvoxInstaller::StepFailed.new(
          "convox api get #{path} failed: #{result.stderr.strip}",
          next_step: "Check the rack with `convox rack --rack #{config.fetch(:stack_name)}`."
        )
      end

      JSON.parse(result.stdout)
    end

    def default_service_domain_name
      require_config(%i[convox_app_name])

      app_name = config.fetch(:convox_app_name)
      default_service = config[:default_service] || 'web'

      convox_api_url = terraform_outputs.dig('api', 'value')
      not_available!('the rack API endpoint (the rack is not installed yet)') if convox_api_url.to_s.empty?

      host = begin
        URI.parse(convox_api_url).host
      rescue URI::InvalidURIError
        nil
      end
      host ||= convox_api_url.split('@').last.split('/').first
      convox_router_host = host.sub(/\Aapi\./, '')

      [default_service, app_name, convox_router_host].join('.').downcase
    end

    def run_convox_command!(cmd, env = {}, rack_arg: true)
      argv = convox_command_argv(cmd, rack_arg)
      return report_would_run(argv) if context.dry_run?

      run!(argv, env: convox_env.merge(env))
      true
    end

    # Runs a convox command like run_convox_command! and returns its stdout (for `convox build --id`
    # and other commands whose output the script needs). Its stderr is shown only when it fails.
    # In plan and status it reports the command and returns nil.
    def capture_convox_command!(cmd, env = {}, rack_arg: true)
      argv = convox_command_argv(cmd, rack_arg)
      return report_would_run(argv) if context.dry_run?

      result = shell.capture(argv, env: convox_env.merge(env))
      return result.stdout if result.success?

      raise ConvoxInstaller::StepFailed.new(
        "Error running: #{shell.display(argv)} (exit status #{result.exit_code}): " \
        "#{context.masker.mask(result.stderr.strip)}",
        next_step: 'Fix the problem, then run the same command again.'
      )
    end

    # ---- Terraform resources ---------------------------------------------------------

    def add_s3_bucket
      require_config(%i[stack_name s3_bucket_name])
      write_terraform_template(
        's3_bucket',
        step_name: 'terraform_s3_bucket',
        description: 'Write the S3 bucket Terraform config',
        resources: %w[aws_s3_bucket.docs_s3_bucket aws_iam_access_key.docspring_user_access_key]
      ) { s3_template_vars }
    end

    def add_rds_database
      require_config(%i[stack_name random_id])
      generate_setting(:database_password) { SecureRandom.hex(16) }
      write_terraform_template(
        'rds',
        step_name: 'terraform_rds_database',
        description: 'Write the RDS Postgres Terraform config',
        resources: %w[aws_db_instance.rds_database]
      ) { rds_template_vars }
    end

    def add_elasticache_cluster
      require_config(%i[stack_name random_id])
      if elasticache_legacy?
        write_terraform_template(
          'elasticache_legacy',
          file_name: 'elasticache',
          step_name: 'terraform_elasticache',
          description: 'Write the ElastiCache Terraform config (3.x cluster)',
          resources: %w[aws_elasticache_cluster.elasticache_cluster]
        ) { elasticache_legacy_template_vars }
      else
        generate_setting(:elasticache_auth_token) { SecureRandom.hex(32) }
        write_terraform_template(
          'elasticache',
          step_name: 'terraform_elasticache',
          description: 'Write the ElastiCache Redis Terraform config',
          resources: %w[aws_elasticache_replication_group.redis]
        ) { elasticache_template_vars }
      end
    end

    # Writes <name>.tf (and the shared convox_installer.tf) into the rack's Terraform
    # directory. apply_terraform_update! applies them.
    def write_terraform_template(name, file_name: name, step_name: "terraform_#{name}",
                                 description: "Write the #{name} Terraform config", resources: [], &vars_block)
      template_path = File.join(TEMPLATE_DIR, "#{name}.tf.erb")
      raise "Could not find terraform template at: #{template_path}" unless File.exist?(template_path)

      runner.step(step_name, description) do |step|
        plan_unless_rack_installed(step, 'create')
        unless File.directory?(rack_dir)
          raise ConvoxInstaller::PreconditionFailed.new(
            "Could not find the rack's Terraform directory at #{rack_dir}",
            next_step: 'Run install_convox first.'
          )
        end

        vars = vars_block ? vars_block.call : {}
        files = {
          'convox_installer.tf' => render_template('convox_installer', common_template_vars),
          "#{file_name}.tf" => render_template(name, vars)
        }
        changed = files.reject do |file, content|
          path = File.join(rack_dir, file)
          File.exist?(path) && File.read(path) == content
        end
        states = resources.to_h { |address| [address, terraform_resource_exists?(address) ? 'present' : 'missing'] }
        step.info(resources: states) if states.any?
        @terraform_pending = true if changed.any? || states.value?('missing')
        step.skip!('the Terraform config is up to date') if changed.empty?

        main_file = File.join(rack_dir, "#{file_name}.tf")
        exists = File.exist?(main_file)
        step.plan!(action: exists ? 'update' : 'create', state: exists ? 'outdated' : 'missing',
                   files: changed.keys)
        changed.each do |file, content|
          path = File.join(rack_dir, file)
          logger.debug "Writing terraform config to #{path}..."
          File.write(path, content, perm: 0o600)
        end
      end
    end

    def apply_terraform_update!
      runner.step('terraform_apply', 'Apply the Terraform changes') do |step|
        plan_unless_rack_installed(step, 'apply')
        if context.dry_run?
          step.plan!(action: 'apply', state: 'outdated') if @terraform_pending
          step.skip!('the Terraform config and resources are in place (install also checks for drift)')
        end
        check_duplicate_providers!

        terraform = terraform_binary
        Dir.mktmpdir('convox-installer-') do |dir|
          plan_file = File.join(dir, 'convox-installer.tfplan')
          logger.info 'Applying terraform update...'
          result = shell.stream([terraform, 'plan', '-input=false', '-detailed-exitcode', "-out=#{plan_file}",
                                 *color_flags], env: terraform_env, chdir: rack_dir)
          case result.exit_code
          when 0 then step.skip!('Terraform reports no changes')
          when 2
            if ENV['DEBUG_TERRAFORM']
              step.info(note: 'DEBUG_TERRAFORM is set, so the plan was not applied')
            else
              run!([terraform, 'apply', '-input=false', *color_flags, plan_file], env: terraform_env, chdir: rack_dir,
                                                                                  next_step: terraform_next_step)
            end
          else
            raise ConvoxInstaller::StepFailed.new('terraform plan failed', next_step: terraform_next_step)
          end
        end
        reset_terraform_cache!
      end
    end

    # The rack's Terraform state (`terraform state pull`), or {} when there is none.
    def terraform_state
      @terraform_state ||= if File.directory?(rack_dir)
                             result = shell.capture([terraform_binary, 'state', 'pull'], env: terraform_env,
                                                                                         chdir: rack_dir)
                             result.success? && !result.stdout.strip.empty? ? JSON.parse(result.stdout) : {}
                           else
                             {}
                           end
    end

    # The rack's Terraform outputs (`terraform output -json`), or {}.
    def terraform_outputs
      @terraform_outputs ||= if File.directory?(rack_dir)
                               result = shell.capture([terraform_binary, 'output', '-json'], env: terraform_env,
                                                                                             chdir: rack_dir)
                               result.success? && !result.stdout.strip.empty? ? JSON.parse(result.stdout) : {}
                             else
                               {}
                             end
    end

    def terraform_resource(resource_type, resource_name)
      resource = find_terraform_resource(resource_type, resource_name)
      return resource if resource

      not_available!("#{resource_type}.#{resource_name} in the Terraform state")
    end

    def terraform_resource_exists?(address)
      type, name = address.split('.', 2)
      !find_terraform_resource(type, name).nil?
    end

    def s3_bucket_details
      require_config(%i[s3_bucket_name])

      bucket_attributes = resource_attributes!('aws_s3_bucket', 'docs_s3_bucket')
      key_attributes = resource_attributes!('aws_iam_access_key', 'docspring_user_access_key')
      context.masker.add(key_attributes['secret'])

      {
        access_key_id: key_attributes['id'],
        secret_access_key: key_attributes['secret'],
        name: bucket_attributes['bucket']
      }
    end

    def rds_details
      attributes = resource_attributes!('aws_db_instance', 'rds_database')
      context.masker.add(attributes['password'])

      username = attributes['username']
      password = attributes['password']
      endpoint = attributes['endpoint']
      # 3.x URLs name the "app" database (the app creates it), not the instance's db_name.
      {
        postgres_url: "postgres://#{url_encode(username)}:#{url_encode(password)}@#{endpoint}/app",
        host: attributes['address'],
        port: attributes['port'],
        username: username
      }
    end

    def elasticache_details
      if (group = resource_attributes('aws_elasticache_replication_group', 'redis'))
        token = group['auth_token'].to_s.empty? ? config[:elasticache_auth_token] : group['auth_token']
        context.masker.add(token)
        scheme = group['transit_encryption_enabled'] ? 'rediss' : 'redis'
        auth = token.to_s.empty? ? '' : ":#{url_encode(token)}@"
        host = group['primary_endpoint_address']
        port = group['port']
      else
        cluster = resource_attributes!('aws_elasticache_cluster', 'elasticache_cluster')
        node = cluster['cache_nodes'][0]
        scheme = 'redis'
        auth = ''
        host = node['address']
        port = node['port']
      end
      { redis_url: "#{scheme}://#{auth}#{host}:#{port}/0", host: host, port: port }
    end

    def terraform_binary
      context.terraform_binary ||= begin
        preferred = config[:terraform_binary]
        found = preferred ? shell.which(preferred.to_s) : shell.which('terraform') || shell.which('tofu')
        found || preferred || 'terraform'
      end
    end

    # Environment for convox commands: AWS credentials and region, and a PATH where
    # `terraform` runs OpenTofu when terraform_binary is tofu (the Convox CLI always runs
    # `terraform`).
    def convox_env
      aws_session.env.merge(terraform_shim_env)
    end

    def terraform_env
      aws_session.env.merge(
        'AWS_STS_REGIONAL_ENDPOINTS' => 'regional',
        'TF_IN_AUTOMATION' => '1',
        'TF_INPUT' => '0'
      )
    end

    private

    def runner = context.runner
    def shell = context.shell

    def pause(seconds)
      sleep(seconds)
    end

    def convox_argv(*args)
      ['convox', *args, '--rack', config.fetch(:stack_name)]
    end

    def convox_command_argv(cmd, rack_arg)
      argv = cmd.is_a?(Array) ? cmd.map(&:to_s) : Shellwords.split(cmd)
      argv.unshift('convox') unless argv.first == 'convox'
      # Always include the rack as an argument, so that `convox switch` elsewhere can't change
      # which rack a command runs on.
      argv += ['--rack', config.fetch(:stack_name)] if rack_arg
      argv
    end

    def report_would_run(argv)
      logger.info "Would run: #{shell.display(argv)}"
      context.reporter.event('would_run', command: shell.display(argv))
      nil
    end

    def run!(argv, env: {}, chdir: nil, stdin_data: nil, next_step: nil)
      result = shell.stream(argv, env: env, chdir: chdir, stdin_data: stdin_data)
      return result if result.success?

      raise ConvoxInstaller::StepFailed.new(
        "Error running: #{shell.display(argv)} (exit status #{result.exit_code})",
        next_step: next_step || 'See the output above, fix the problem, then run the same command again.'
      )
    end

    def plan_unless_rack_installed(step, action)
      return unless context.dry_run?
      return if rack_install_state == :installed

      step.plan!(action: action, state: 'unknown', reason: 'the rack is not installed yet')
    end

    def rack_install_command
      argv = %w[convox rack install]
      argv += ['--version', config[:convox_rack_version].to_s] if present?(config[:convox_rack_version])
      argv += ['aws', config.fetch(:stack_name),
               "node_type=#{config.fetch(:instance_type)}",
               "region=#{config.fetch(:aws_region)}"]
      # proxy_protocol=true by default, so the app sees client IPs.
      argv << "proxy_protocol=#{bool_setting(:convox_proxy_protocol, true)}"
      zones = config[:availability_zones]
      zones = US_EAST_1_ZONES if !present?(zones) && config.fetch(:aws_region) == 'us-east-1'
      argv << "availability_zones=#{zones}" if present?(zones)
      argv + extra_rack_params
    end

    def extra_rack_params
      params = config[:convox_rack_params]
      case params
      when nil, '' then []
      when Hash then params.map { |k, val| "#{k}=#{val}" }
      when Array then params.map(&:to_s)
      else Shellwords.split(params.to_s)
      end
    end

    def resume_rack_install
      terraform = terraform_binary
      # Always init: a failed `convox rack install` can leave a .terraform directory with only some of the providers
      # (the registry failed part of the way through), and apply then fails with "no version is selected". Init does
      # nothing when the providers are already there.
      run!([terraform, 'init', '-input=false', '-upgrade', *color_flags],
           env: terraform_env, chdir: rack_dir,
           next_step: 'Fix the problem shown above (a registry or network error usually goes away), then run the ' \
                      'same command again.')
      run!([terraform, 'apply', '-auto-approve', '-input=false', *color_flags], env: terraform_env, chdir: rack_dir,
                                                                                next_step: terraform_next_step)
    end

    def terraform_next_step
      "Fix the problem shown above, then run the same command again. To look at the plan yourself: cd #{rack_dir} " \
        "&& #{File.basename(terraform_binary)} plan"
    end

    def color_flags
      context.json? ? ['-no-color'] : []
    end

    def current_rack_name
      return unless File.exist?(current_file)

      JSON.parse(File.read(current_file))['name']
    rescue JSON::ParserError
      nil
    end

    def terraform_shim_env
      binary = terraform_binary
      return {} if File.basename(binary) == 'terraform'

      @terraform_shim_dir ||= begin
        dir = Dir.mktmpdir('convox-installer-tofu-')
        File.symlink(binary, File.join(dir, 'terraform'))
        at_exit { FileUtils.rm_rf(dir) }
        dir
      end
      { 'PATH' => [@terraform_shim_dir, ENV.fetch('PATH', '')].join(File::PATH_SEPARATOR) }
    end

    def reset_terraform_cache!
      @terraform_state = nil
      @terraform_outputs = nil
      @terraform_pending = false
    end

    def find_terraform_resource(resource_type, resource_name)
      Array(terraform_state['resources']).find do |resource|
        resource['module'].nil? && resource['mode'] != 'data' &&
          resource['type'] == resource_type && resource['name'] == resource_name
      end
    end

    def resource_attributes(resource_type, resource_name)
      find_terraform_resource(resource_type, resource_name)&.dig('instances', 0, 'attributes')
    end

    def resource_attributes!(resource_type, resource_name)
      terraform_resource(resource_type, resource_name).dig('instances', 0, 'attributes')
    end

    def not_available!(what)
      message = "#{what} is not available yet."
      raise ConvoxInstaller::NotYetAvailable, message if context.dry_run?

      raise ConvoxInstaller::PreconditionFailed.new(
        "Could not find #{what}.",
        next_step: 'Call the step that creates it first (install_convox, then add_* and apply_terraform_update!).'
      )
    end

    def check_duplicate_providers!
      files = Dir.glob(File.join(rack_dir, '*.tf')).reject do |path|
        %w[main.tf convox_installer.tf].include?(File.basename(path))
      end
      legacy = files.select { |path| File.read(path).match?(/^\s*provider\s+"aws"/) }
      return if legacy.empty?

      raise ConvoxInstaller::PreconditionFailed.new(
        "#{legacy.map { |p| File.basename(p) }.join(', ')} in #{rack_dir} still configures the aws provider, " \
        'which convox_installer.tf now does.',
        next_step: 'Call add_s3_bucket before apply_terraform_update! so s3_bucket.tf is rewritten ' \
                   '(or remove the provider block from that file).'
      )
    end

    def render_template(name, vars)
      TemplateContext.new(vars).render(File.read(File.join(TEMPLATE_DIR, "#{name}.tf.erb")))
    end

    def generate_setting(key)
      return if present?(config[key])

      config[key] = yield
      context.masker.add(config[key])
      @on_config_change&.call(key, config[key])
    end

    def elasticache_legacy?
      legacy = config[:elasticache_legacy_cluster]
      return ConvoxInstaller::Settings.truthy?(legacy) if present?(legacy)

      !find_terraform_resource('aws_elasticache_cluster', 'elasticache_cluster').nil?
    end

    def common_template_vars
      { region: config.fetch(:aws_region) }
    end

    def name_prefix
      "#{config.fetch(:stack_name)}-"
    end

    def s3_template_vars
      bucket_name = "#{name_prefix}#{config.fetch(:s3_bucket_name)}"
      existing = resource_attributes('aws_s3_bucket', 'docs_s3_bucket')
      new_bucket = existing.nil?
      versioning = setting(:s3_bucket_versioning, existing_versioning_status(existing))
      versioning = versioning.to_s.capitalize
      unless %w[Enabled Suspended Disabled].include?(versioning)
        raise ConvoxInstaller::MissingInput.new('s3_bucket_versioning must be Enabled, Suspended or Disabled.',
                                                invalid: { s3_bucket_versioning: 'is not valid' })
      end

      lifecycle_days = Integer(setting(:s3_bucket_noncurrent_version_expiration_days, 30))
      {
        bucket_name: bucket_name,
        iam_user_name: bucket_name,
        cors_rules: cors_rules_hcl(config[:s3_bucket_cors_rule]),
        versioning: versioning,
        # Settings that could change how an existing bucket behaves for the app (ACLs,
        # lifecycle rules made outside Terraform) are only added to new buckets, or when
        # set explicitly or already managed.
        ownership_controls: new_bucket || managed?('aws_s3_bucket_ownership_controls', 'docs_s3_bucket'),
        lifecycle: versioning == 'Enabled' && lifecycle_days.positive? &&
          (new_bucket || present?(config[:s3_bucket_noncurrent_version_expiration_days]) ||
            managed?('aws_s3_bucket_lifecycle_configuration', 'docs_s3_bucket')),
        noncurrent_days: lifecycle_days
      }
    end

    def existing_versioning_status(bucket)
      return 'Enabled' if bucket.nil?

      managed = resource_attributes('aws_s3_bucket_versioning', 'docs_s3_bucket')
      return managed.dig('versioning_configuration', 0, 'status') if managed

      bucket.dig('versioning', 0, 'enabled') ? 'Enabled' : 'Disabled'
    end

    def managed?(type, name)
      !find_terraform_resource(type, name).nil?
    end

    def cors_rules_hcl(value)
      case value
      when nil then nil
      when String then value.strip.empty? ? nil : indent_hcl(value)
      when Hash then cors_rules_hcl([value])
      when Array then value.map { |rule| cors_rule_block(rule.transform_keys(&:to_s)) }.join("\n")
      else raise ConvoxInstaller::MissingInput.new('s3_bucket_cors_rule must be a cors_rule block or a list of rules.',
                                                   invalid: { s3_bucket_cors_rule: 'is not valid' })
      end
    end

    # Re-indents a cors_rule block written in the script, so it sits two spaces in.
    def indent_hcl(text)
      lines = text.lines.map(&:rstrip).drop_while(&:empty?).reverse.drop_while(&:empty?).reverse
      indent = lines.reject(&:empty?).map { |line| line[/\A */].length }.min || 0
      lines.map { |line| line.empty? ? '' : "  #{line[indent..]}" }.join("\n")
    end

    def cors_rule_block(rule)
      hcl = TemplateContext.new({})
      lines = ['  cors_rule {']
      %w[allowed_headers allowed_methods allowed_origins expose_headers].each do |key|
        next unless rule.key?(key)

        lines << "    #{key} = [#{Array(rule[key]).map { |v| hcl.hcl_string(v) }.join(', ')}]"
      end
      lines << "    max_age_seconds = #{Integer(rule['max_age_seconds'])}" if rule.key?('max_age_seconds')
      lines << "    id = #{hcl.hcl_string(rule['id'])}" if rule.key?('id')
      lines << '  }'
      lines.join("\n")
    end

    def rds_template_vars
      identifier = "#{name_prefix}rds-#{config.fetch(:random_id)}"
      existing = resource_attributes('aws_db_instance', 'rds_database')
      storage_encrypted = bool_setting(:database_storage_encrypted, existing ? existing['storage_encrypted'] : true)
      if existing && storage_encrypted != existing['storage_encrypted']
        raise ConvoxInstaller::PreconditionFailed.new(
          "database_storage_encrypted=#{storage_encrypted} would replace the existing database #{identifier}.",
          next_step: 'Remove database_storage_encrypted from the settings. To encrypt an existing database, ' \
                     'restore an encrypted copy of a snapshot by hand.'
        )
      end

      {
        identifier: identifier,
        db_name: "#{config.fetch(:stack_name).tr('-', '_')}_database",
        engine: setting(:database_engine, existing&.fetch('engine', nil) || 'postgres'),
        engine_version: setting(:database_engine_version) do
          existing ? existing_engine_version(identifier, existing) : '17'
        end,
        instance_class: setting(:database_instance_class, existing&.fetch('instance_class', nil) || 'db.t3.small'),
        allocated_storage: Integer(setting(:database_allocated_storage,
                                           existing&.fetch('allocated_storage', nil) || 30)),
        storage_type: setting(:database_storage_type, existing ? existing['storage_type'] || 'gp2' : 'gp3'),
        storage_encrypted: storage_encrypted,
        multi_az: bool_setting(:database_multi_az, existing ? existing.fetch('multi_az', true) : true),
        backup_retention_period: Integer(setting(:database_backup_retention_period,
                                                 existing&.fetch('backup_retention_period', nil) || 7)),
        deletion_protection: bool_setting(:database_deletion_protection, true),
        allow_major_version_upgrade: bool_setting(:database_allow_major_version_upgrade, false),
        username: setting(:database_username, existing&.fetch('username', nil) || 'app'),
        password: config.fetch(:database_password),
        final_snapshot_identifier: "#{identifier}-final-snapshot",
        subnet_group_name: "#{name_prefix}rds-subnetgroup-#{config.fetch(:random_id)}",
        security_group_name: "#{name_prefix}rds-database-securitygroup-#{config.fetch(:random_id)}"
      }
    end

    # AWS upgrades minor versions automatically, and the AWS provider then records the
    # running version, so the config must name it or Terraform plans a downgrade.
    def existing_engine_version(identifier, existing)
      result = shell.capture(['aws', 'rds', 'describe-db-instances', '--db-instance-identifier', identifier,
                              '--query', 'DBInstances[0].EngineVersion', '--output', 'text'], env: aws_session.env)
      live = result.stdout.strip
      return live if result.success? && live.match?(/\A\d+(\.\d+)*\z/)

      existing['engine_version_actual'].to_s.empty? ? existing['engine_version'] : existing['engine_version_actual']
    end

    def elasticache_template_vars
      random_id = config.fetch(:random_id)
      existing = resource_attributes('aws_elasticache_replication_group', 'redis')
      engine = setting(:elasticache_engine, existing&.fetch('engine', nil) || 'redis')
      nodes = Integer(setting(:elasticache_num_cache_nodes, existing&.fetch('num_cache_clusters', nil) || 1))
      # Replication group IDs are at most 40 characters.
      stack = config.fetch(:stack_name)[0, 40 - "-redis-#{random_id}".length].sub(/-+\z/, '')
      {
        replication_group_id: "#{stack}-redis-#{random_id}",
        description: "Redis for the #{config.fetch(:stack_name)} Convox rack (managed by convox_installer)",
        engine: engine,
        engine_version: setting(:elasticache_engine_version,
                                existing&.fetch('engine_version', nil) || (engine == 'valkey' ? '8.0' : '7.1')),
        node_type: setting(:elasticache_node_type, existing&.fetch('node_type', nil) || 'cache.t3.medium'),
        num_cache_clusters: nodes,
        failover: nodes > 1,
        port: Integer(setting(:elasticache_port, 6379)),
        auth_token: config.fetch(:elasticache_auth_token),
        subnet_group_name: "#{name_prefix}elasticache-cluster-subnetgroup-#{random_id}",
        security_group_name: "#{name_prefix}elasticache-securitygroup-#{random_id}"
      }
    end

    def elasticache_legacy_template_vars
      random_id = config.fetch(:random_id)
      existing = resource_attributes('aws_elasticache_cluster', 'elasticache_cluster')
      {
        cluster_id: "#{name_prefix}elasticache-#{random_id}",
        engine: setting(:elasticache_engine, existing&.fetch('engine', nil) || 'redis'),
        engine_version: setting(:elasticache_engine_version, existing&.fetch('engine_version', nil) || '7.1'),
        node_type: setting(:elasticache_node_type, existing&.fetch('node_type', nil) || 'cache.t3.medium'),
        num_cache_nodes: Integer(setting(:elasticache_num_cache_nodes, existing&.fetch('num_cache_nodes', nil) || 1)),
        port: Integer(setting(:elasticache_port, existing&.fetch('port', nil) || 6379)),
        subnet_group_name: "#{name_prefix}elasticache-cluster-subnetgroup-#{random_id}",
        security_group_name: "#{name_prefix}elasticache-securitygroup-#{random_id}"
      }
    end

    def setting(key, default = nil)
      value = config[key]
      return value if present?(value)

      block_given? ? yield : default
    end

    def bool_setting(key, default)
      value = config[key]
      return ConvoxInstaller::Settings.truthy?(value) if present?(value)

      default ? true : false
    end

    def url_encode(value)
      value.to_s.gsub(/[^A-Za-z0-9\-._~]/) { |c| c.bytes.map { |b| format('%%%02X', b) }.join }
    end

    def present?(value)
      !value.nil? && !value.to_s.strip.empty?
    end

    def require_config(required_keys)
      missing = required_keys.reject { |k| present?(config[k]) }
      return if missing.empty?

      raise ConvoxInstaller::MissingInput.new(
        "#{missing.join(', ')} #{missing.one? ? 'is' : 'are'} missing from the config!",
        missing: missing,
        next_step: "Add #{missing.map { |k| ConvoxInstaller::Settings.flag_name(k) }.join(', ')} " \
                   '(or the environment variables or config file entries), or add prompts for them.'
      )
    end
  end
end
