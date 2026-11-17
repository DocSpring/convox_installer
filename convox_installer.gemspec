# frozen_string_literal: true

$LOAD_PATH.push File.expand_path('lib', __dir__)
require 'convox_installer/version'

Gem::Specification.new do |s|
  s.name = 'convox_installer'
  s.version = ConvoxInstaller::VERSION
  s.platform = Gem::Platform::RUBY
  s.authors = ['DocSpring, Inc.']
  s.email = ['support@docspring.com']
  s.homepage = 'https://github.com/DocSpring/convox_installer'
  s.summary = 'Write installation scripts that set up a Convox v3 rack and an app on AWS'
  s.description = 'A Ruby DSL for installation scripts that install a Convox v3 rack on AWS, add an S3 bucket, ' \
                  'RDS Postgres and ElastiCache Redis with Terraform, and deploy an app. Scripts are idempotent ' \
                  'and resumable, and run interactively or unattended with JSON output.'
  s.license = 'MIT'
  s.required_ruby_version = '>= 3.2'

  s.add_dependency 'highline', '>= 2.0', '< 4'
  # logger leaves Ruby's default gems in Ruby 3.5.
  s.add_dependency 'logger', '>= 1.5'

  s.files = Dir['lib/**/*.rb', 'terraform/*.erb', 'examples/*.rb', 'README.md', 'CHANGELOG.md', 'AGENTS.md', 'LICENSE']
  s.executables = []
  s.require_paths = ['lib']
  s.metadata['rubygems_mfa_required'] = 'true'
  s.metadata['changelog_uri'] = 'https://github.com/DocSpring/convox_installer/blob/master/CHANGELOG.md'
  s.metadata['source_code_uri'] = 'https://github.com/DocSpring/convox_installer'
end
