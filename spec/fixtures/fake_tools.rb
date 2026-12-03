# frozen_string_literal: true

# Fake convox, aws and terraform commands for the end-to-end spec. Each fake executable is a
# small sh wrapper that runs this file with the tool name. State lives in FAKE_STATE_DIR.
# Nothing here talks to AWS or Convox.

require 'json'
require 'fileutils'
require 'digest'

module FakeTools
  module_function

  def state_dir = ENV.fetch('FAKE_STATE_DIR')
  def state_file = File.join(state_dir, 'state.json')

  def state
    @state ||= File.exist?(state_file) ? JSON.parse(File.read(state_file)) : {}
  end

  def save
    File.write(state_file, JSON.generate(state))
  end

  def log_call(tool, argv)
    entry = { tool: tool, argv: argv, aws_key: ENV.fetch('AWS_ACCESS_KEY_ID', nil), cwd: Dir.pwd }
    File.open(File.join(state_dir, 'calls.log'), 'a') { |f| f.puts(JSON.generate(entry)) }
  end

  def rack_arg(argv)
    index = argv.index('--rack')
    index ? argv[index + 1] : nil
  end

  def rack_dir(name)
    File.join(ENV.fetch('CONVOX_CONFIG'), 'racks', name)
  end

  def run(tool, argv)
    log_call(tool, argv)
    case tool
    when 'aws' then aws(argv)
    when 'convox' then convox(argv)
    when 'terraform' then terraform(argv)
    end
  ensure
    save
  end

  def aws(argv)
    case argv.first(2)
    when ['--version'] then puts 'aws-cli/2.31.0 Python/3.13.0 Linux/6.8 exe/x86_64'
    when %w[configure export-credentials]
      puts JSON.generate(Version: 1, AccessKeyId: 'ASIAFAKE', SecretAccessKey: 'fake-exported-secret',
                         SessionToken: 'fake-session-token', Expiration: (Time.now + 3600).utc.strftime('%FT%TZ'))
    when %w[rds describe-db-instances]
      db = (state['resources'] || []).find { |r| r['type'] == 'aws_db_instance' }
      puts db.dig('instances', 0, 'attributes', 'engine_version')
    when %w[sts get-caller-identity]
      puts JSON.generate(Account: '123456789012', Arn: 'arn:aws:sts::123456789012:assumed-role/Admin/agent')
    else
      warn "fake aws: unsupported #{argv.join(' ')}"
      exit 254
    end
  end

  def convox(argv)
    if argv == ['--version']
      puts '3.26.0'
      return
    end

    rack = rack_arg(argv)
    case argv.first(2)
    when %w[rack install]
      name = argv[argv.index('aws') + 1]
      FileUtils.mkdir_p(File.join(rack_dir(name), '.terraform'))
      File.write(File.join(rack_dir(name), 'main.tf'), "module \"system\" {}\n")
      state['installed'] = name
      puts "Installing #{name}... OK"
    when %w[api get]
      path = argv[2]
      data = case path
             when '/system' then { name: rack, provider: 'aws', version: '3.26.0' }
             when '/apps' then (state['apps'] || []).map { |a| { name: a } }
             when '/registries' then (state['registries'] || []).map { |r| { server: r } }
             else state['deployed'] ? [{ name: 'web' }] : []
             end
      puts JSON.generate(data)
    when %w[apps create] then (state['apps'] ||= []) << argv[2]
    when %w[registries add] then (state['registries'] ||= []) << argv[2]
    when %w[env --app] then (state['env'] || {}).each { |k, v| puts "#{k}=#{v}" }
    when %w[env set]
      env = (state['env'] ||= {})
      $stdin.read.each_line do |line|
        k, v = line.chomp.split('=', 2)
        env[k] = v
      end
      puts 'Setting... OK'
    else
      case argv.first
      when 'switch' then File.write(File.join(ENV.fetch('CONVOX_CONFIG'), 'current'),
                                    JSON.generate(name: argv[1], type: 'terraform'))
      when 'deploy' then state['deployed'] = true
      when 'build' then puts 'RFAKE12345'
      when 'releases'
        unless argv[1] == 'promote'
          warn "fake convox: unsupported #{argv.join(' ')}"
          exit 1
        end
        state['promoted'] = argv[2]
        state['deployed'] = true
      when 'run' then state['ran'] = (state['ran'] || []) << argv[1..].join(' ')
      else
        warn "fake convox: unsupported #{argv.join(' ')}"
        exit 1
      end
    end
  end

  def tf_files_digest
    Digest::SHA256.hexdigest(Dir.glob('*.tf').map { |f| File.read(f) }.join)
  end

  def terraform(argv)
    case argv.first
    when 'version' then puts JSON.generate(terraform_version: '1.13.4')
    when 'output'
      outputs = state['installed'] ? { api: { value: 'https://convox:fake-api-pw@api.fake123.convox.cloud' } } : {}
      puts JSON.generate(outputs)
    when 'state' then puts JSON.generate(version: 4, resources: state['resources'] || [])
    when 'plan' then exit(state['applied_digest'] == tf_files_digest ? 0 : 2)
    when 'apply'
      state['applied_digest'] = tf_files_digest
      state['resources'] = applied_resources
      puts 'Apply complete!'
    else
      warn "fake terraform: unsupported #{argv.join(' ')}"
      exit 1
    end
  end

  def resource(type, name, attributes)
    { mode: 'managed', type: type, name: name, instances: [{ attributes: attributes }] }
  end

  # The attributes of one resource block in a .tf file in the current directory, as
  # Terraform would record them in its state (only the simple `key = value` lines).
  def block_attributes(file, type, name)
    return nil unless File.exist?(file)

    block = File.read(file)[/^resource "#{type}" "#{name}" \{\n(.*?)^\}/m, 1]
    return nil unless block

    block.lines.each_with_object({}) do |line, attributes|
      key, value = line.strip.split(/\s*=\s*/, 2)
      next unless value && key.match?(/\A[a-z_]+\z/)

      attributes[key] = case value
                        when 'true', 'false' then value == 'true'
                        when /\A\d+\z/ then Integer(value)
                        when /\A"/ then JSON.parse(value)
                        end
    end.compact
  end

  def applied_resources
    resources = []
    if (bucket = block_attributes('s3_bucket.tf', 'aws_s3_bucket', 'docs_s3_bucket'))
      resources << resource('aws_s3_bucket', 'docs_s3_bucket', bucket)
      status = File.read('s3_bucket.tf')[/status = "(\w+)"/, 1]
      resources << resource('aws_s3_bucket_versioning', 'docs_s3_bucket',
                            versioning_configuration: [{ status: status }])
      resources << resource('aws_s3_bucket_ownership_controls', 'docs_s3_bucket', {})
      if File.read('s3_bucket.tf').include?('aws_s3_bucket_lifecycle_configuration')
        resources << resource('aws_s3_bucket_lifecycle_configuration', 'docs_s3_bucket', {})
      end
      resources << resource('aws_iam_access_key', 'docspring_user_access_key', id: 'AKIAFAKEAPP',
                                                                               secret: 'fake-app-secret')
    end
    if (db = block_attributes('rds.tf', 'aws_db_instance', 'rds_database'))
      resources << resource('aws_db_instance', 'rds_database',
                            db.merge('endpoint' => 'db.fake:5432', 'address' => 'db.fake', 'port' => 5432))
    end
    if (redis = block_attributes('elasticache.tf', 'aws_elasticache_replication_group', 'redis'))
      resources << resource('aws_elasticache_replication_group', 'redis',
                            redis.merge('primary_endpoint_address' => 'redis.fake'))
    end
    resources
  end
end

FakeTools.run(ARGV.shift, ARGV) if $PROGRAM_NAME == __FILE__
