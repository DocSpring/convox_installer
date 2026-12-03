# frozen_string_literal: true

module ConvoxInstaller
  # Settings the gem itself reads, besides the prompts in a script. Every setting (these and
  # every prompt key) can come from a command-line flag, an environment variable or the
  # config file. This table drives `--help`, the per-setting flags and the README.
  module Settings
    # persist: false keeps a value out of the config file when it came from the
    # environment or a flag (AWS credentials belong to the credential chain, not the file).
    KNOWN = {
      aws_region: {
        title: 'AWS Region',
        env: %w[AWS_REGION AWS_DEFAULT_REGION],
        description: 'AWS region for the rack and its resources.'
      },
      aws_profile: {
        title: 'AWS Profile',
        env: %w[AWS_PROFILE],
        description: 'AWS CLI profile to use (SSO, assumed role or keys). ' \
                     'Leave unset to use the default credential chain.'
      },
      aws_account_id: {
        title: 'AWS Account ID',
        env: %w[AWS_ACCOUNT_ID],
        description: 'The AWS account to install into. Saved after the first confirmation; ' \
                     'the installer stops if the credentials belong to a different account.'
      },
      aws_access_key_id: {
        title: 'AWS Access Key ID',
        env: %w[AWS_ACCESS_KEY_ID],
        secret: false,
        persist: false,
        description: 'Explicit access key (still accepted for older scripts). Prefer a profile or SSO.'
      },
      aws_secret_access_key: {
        title: 'AWS Secret Access Key',
        env: %w[AWS_SECRET_ACCESS_KEY],
        secret: true,
        persist: false,
        description: 'Explicit secret key, used with aws_access_key_id.'
      },
      aws_session_token: {
        title: 'AWS Session Token',
        env: %w[AWS_SESSION_TOKEN],
        secret: true,
        persist: false,
        description: 'Session token for temporary explicit credentials.'
      },
      terraform_binary: {
        title: 'Terraform binary',
        description: 'terraform, tofu, or a path to either. Default: terraform if installed, otherwise tofu.'
      },
      convox_rack_version: {
        title: 'Convox rack version',
        description: 'Rack version for `convox rack install --version`. Default: the latest release.'
      },
      convox_rack_params: {
        title: 'Extra rack parameters',
        description: 'More `convox rack install` parameters, as key=value pairs separated by spaces ' \
                     '(or a Hash in the config file). Example: high_availability=false build_node_enabled=true'
      },
      convox_proxy_protocol: {
        title: 'Proxy protocol',
        description: 'Rack parameter proxy_protocol, which passes client IPs to the app. Default: true.'
      },
      availability_zones: {
        title: 'Availability zones',
        description: 'Comma-separated availability zones for the rack (at least 3). ' \
                     'Default: chosen by AWS, except us-east-1 where us-east-1c is left out.'
      },
      convox_api_timeout: {
        title: 'Rack API timeout',
        description: 'Seconds to wait for the rack API to answer after an install. Default: 360.'
      },
      convox_app_name: { title: 'Convox App Name', description: 'Name of the Convox app.' },
      default_service: {
        title: 'Default service',
        description: 'Service whose *.convox.cloud domain default_service_domain_name returns. Default: web.'
      },
      docker_registry_url: { title: 'Docker Registry URL', description: 'Private registry server to add.' },
      docker_registry_username: { title: 'Docker Registry Username', description: 'Registry username.' },
      docker_registry_password: { title: 'Docker Registry Password', secret: true, description: 'Registry password.' },
      s3_bucket_name: {
        title: 'S3 bucket name',
        description: 'Bucket name suffix; the bucket is named <stack_name>-<s3_bucket_name>.'
      },
      s3_bucket_cors_rule: {
        title: 'S3 CORS rule',
        description: 'CORS rules: a Terraform `cors_rule { ... }` block, or a list of rule hashes in the config file.'
      },
      s3_bucket_versioning: {
        title: 'S3 versioning',
        description: 'Enabled, Suspended or Disabled. Default: Enabled for new buckets; existing buckets keep theirs.'
      },
      s3_bucket_noncurrent_version_expiration_days: {
        title: 'S3 old version expiry',
        description: 'Days to keep old object versions when versioning is on. Default: 30.'
      },
      database_username: { title: 'Database username', description: 'RDS master username. Default: app.' },
      database_password: {
        title: 'Database password',
        secret: true,
        description: 'RDS master password. Generated and saved to the config file if not set.'
      },
      database_engine_version: {
        title: 'Postgres version',
        description: 'RDS Postgres engine version. Default: 17 for new databases; existing databases keep theirs.'
      },
      database_instance_class: { title: 'RDS instance class', description: 'Default: db.t3.small.' },
      database_allocated_storage: { title: 'RDS storage (GiB)', description: 'Default: 30.' },
      database_storage_type: { title: 'RDS storage type', description: 'Default: gp3 for new databases.' },
      database_storage_encrypted: {
        title: 'RDS storage encryption',
        description: 'Default: true for new databases. Changing it on an existing database would replace it, ' \
                     'so the installer refuses.'
      },
      database_multi_az: { title: 'RDS Multi-AZ', description: 'Default: true.' },
      database_backup_retention_period: {
        title: 'RDS backup retention (days)',
        description: 'Default: 7 for new databases.'
      },
      database_deletion_protection: { title: 'RDS deletion protection', description: 'Default: true.' },
      database_allow_major_version_upgrade: {
        title: 'Allow Postgres major upgrade',
        description: 'Set to true when you change database_engine_version to a new major version. Default: false.'
      },
      elasticache_engine: { title: 'ElastiCache engine', description: 'redis or valkey. Default: redis.' },
      elasticache_engine_version: { title: 'ElastiCache version', description: 'Default: 7.1.' },
      elasticache_node_type: { title: 'ElastiCache node type', description: 'Default: cache.t3.medium.' },
      elasticache_num_cache_nodes: {
        title: 'ElastiCache nodes',
        description: 'Default: 1. With 2 or more, automatic failover and Multi-AZ are turned on.'
      },
      elasticache_port: { title: 'ElastiCache port', description: 'Default: 6379.' },
      elasticache_auth_token: {
        title: 'ElastiCache auth token',
        secret: true,
        description: 'Redis AUTH token. Generated and saved to the config file if not set.'
      },
      elasticache_legacy_cluster: {
        title: 'ElastiCache legacy cluster',
        description: 'true keeps the 3.x single-node cluster without TLS or AUTH. Default: true when that ' \
                     'cluster already exists in the Terraform state, otherwise false.'
      }
    }.freeze

    module_function

    # Environment variables for a setting, in order of precedence. plain: true adds the bare
    # upper-case name (STACK_NAME), which 3.x read for every prompt. The gem's own settings
    # without a prompt don't use bare names, so a DATABASE_PASSWORD in your shell for some
    # other project isn't picked up.
    def env_names(key, plain: true)
      key = key.to_sym
      names = ["CONVOX_INSTALLER_#{key.to_s.upcase}"]
      names << key.to_s.upcase if plain
      names += KNOWN.dig(key, :env) || []
      names.uniq
    end

    def flag_name(key)
      "--#{key.to_s.tr('_', '-')}"
    end

    def persist?(key)
      KNOWN.dig(key.to_sym, :persist) != false
    end

    def truthy?(value)
      case value
      when true then true
      when false, nil then false
      else %w[1 true yes y on enabled].include?(value.to_s.strip.downcase)
      end
    end

    def boolean?(value)
      [true, false].include?(value) ||
        %w[1 0 true false yes no y n on off enabled disabled].include?(value.to_s.strip.downcase)
    end
  end
end
