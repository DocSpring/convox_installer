#!/usr/bin/env ruby
# frozen_string_literal: true

# A complete installation script. Copy it into your own repository, then change the prompts
# and the app setup at the end. A real script loads the gem with bundler/inline:
#
#   require 'bundler/inline'
#   gemfile do
#     source 'https://rubygems.org'
#     gem 'convox_installer', '~> 4.0'
#   end
#
# Run it:
#
#   ruby install.rb                 # interactive install (re-run to resume)
#   ruby install.rb plan            # what would change, without changing anything
#   ruby install.rb status          # what exists now
#   ruby install.rb --yes --json --docker-registry-username ... --docker-registry-password ...

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'convox_installer'
include ConvoxInstaller

S3_BUCKET_CORS_RULE = <<~TERRAFORM
  cors_rule {
    allowed_headers = ["Authorization", "cache-control", "x-requested-with"]
    allowed_methods = ["PUT", "POST", "GET"]
    allowed_origins = ["*"]
    expose_headers  = []
    max_age_seconds = 3000
  }
TERRAFORM

@prompts = ConvoxInstaller::Config::DEFAULT_PROMPTS + [
  {
    section: 'Docker Registry Authentication',
    info: "You should have received authentication details for the Docker Registry\n" \
          'via email. If not, please contact support@example.com'
  },
  {
    key: :docker_registry_url,
    title: 'Docker Registry URL',
    value: '123456789012.dkr.ecr.us-east-1.amazonaws.com'
  },
  {
    key: :docker_registry_username,
    title: 'Docker Registry Username'
  },
  {
    key: :docker_registry_password,
    title: 'Docker Registry Password'
  },
  {
    key: :convox_app_name,
    title: 'Convox App Name',
    value: 'example-app'
  },
  {
    key: :admin_email,
    title: 'Admin User Email',
    prompt: 'Please enter the email address you would like to use for the default admin user',
    default: 'admin@example.com'
  },
  {
    key: :admin_password,
    title: 'Admin User Password',
    value: -> { SecureRandom.hex(8) }
  },
  {
    key: :s3_bucket_name,
    title: 'S3 Bucket for Uploads',
    value: -> { "app-uploads-#{SecureRandom.hex(4)}" }
  },
  {
    key: :s3_bucket_cors_rule,
    value: S3_BUCKET_CORS_RULE,
    hidden: true
  },
  {
    key: :secret_key_base,
    value: -> { SecureRandom.hex(64) },
    hidden: true
  },
  {
    key: :database_username,
    value: 'example_app',
    hidden: true
  }
]

ensure_requirements!
settings = prompt_for_config

backup_convox_host_and_rack
install_convox
validate_convox_rack_and_write_current!
validate_convox_rack_api!

create_convox_app!
set_default_app_for_directory!
add_docker_registry!

add_s3_bucket
add_rds_database
add_elasticache_cluster
apply_terraform_update!

domain = default_service_domain_name
result_output(:domain, domain)

set_convox_env!(
  'DATABASE_URL' => rds_details[:postgres_url],
  'REDIS_URL' => elasticache_details[:redis_url],
  'AWS_ACCESS_KEY_ID' => s3_bucket_details[:access_key_id],
  'AWS_SECRET_ACCESS_KEY' => s3_bucket_details[:secret_access_key],
  'AWS_S3_BUCKET' => s3_bucket_details[:name],
  'AWS_REGION' => settings.fetch(:aws_region),
  'SECRET_KEY_BASE' => settings.fetch(:secret_key_base),
  'ADMIN_EMAIL' => settings.fetch(:admin_email),
  'ADMIN_PASSWORD' => settings.fetch(:admin_password),
  'DOMAIN_NAME' => domain
)

step 'initial_deploy', 'Deploy the app for the first time',
     check: -> { convox_processes.any? { |process| process['name'] == 'web' } } do
  run_convox_command! 'deploy --wait'
end

step 'database_setup', 'Set up the database', check: -> { config[:database_setup_done] } do
  run_convox_command! 'run web rake db:prepare'
  config[:database_setup_done] = 'true'
end

return if dry_run?

puts
logger.info 'All done!'
puts
puts "You can now visit https://#{domain} and sign in as #{settings.fetch(:admin_email)}."
puts "The admin password is saved in #{config.path} (admin_password)."
puts
puts 'You can configure a custom domain name, auto-scaling, and other options in convox.yml.'
puts 'To deploy your changes, run: convox deploy --wait'
puts
puts 'To remove everything from your AWS account, in this order:'
puts
puts " 1) Turn off deletion protection for the database: aws rds modify-db-instance \\\n      " \
     "--db-instance-identifier #{settings.fetch(:stack_name)}-rds-#{settings.fetch(:random_id)} " \
     '--no-deletion-protection --apply-immediately'
puts " 2) Empty the #{s3_bucket_details[:name]} bucket (the S3 console's Empty button removes old versions too)."
puts " 3) Delete the app: convox apps delete #{settings.fetch(:convox_app_name)}"
puts ' 4) Uninstall the rack (deletes its AWS resources with Terraform): ' \
     "convox rack uninstall #{settings.fetch(:stack_name)}"
puts
