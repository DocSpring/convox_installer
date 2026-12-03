# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'json'
require 'stringio'
require 'tmpdir'
require 'webmock/rspec'
require 'convox_installer'

Dir[File.join(__dir__, 'support/**/*.rb')].each { |f| require f }

# No network: the gem makes no HTTP calls, and specs must not either.
WebMock.disable_net_connect!

RSpec.configure do |config|
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.shared_context_metadata_behavior = :apply_to_host_groups
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed

  config.include SpecHelpers

  # No real command may run in a spec: every Shell gets this executor unless a spec
  # passes its own.
  config.before do
    ConvoxInstaller::Shell.executor = RefusingExecutor.new
  end

  config.after do
    ConvoxInstaller::Shell.executor = nil
  end
end
