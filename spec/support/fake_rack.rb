# frozen_string_literal: true

# A temporary Convox config directory (CONVOX_CONFIG) with an optional rack directory,
# plus fake terraform output/state commands that read from instance variables, so a spec
# can change the "state" as commands run.
module FakeRack
  API_URL = 'https://convox:rack-api-password-1234@api.abc123def456.convox.cloud'

  def with_convox_config_dir
    dir = Dir.mktmpdir('convox-config-')
    previous = ENV.fetch('CONVOX_CONFIG', nil)
    ENV['CONVOX_CONFIG'] = dir
    yield dir
  ensure
    previous.nil? ? ENV.delete('CONVOX_CONFIG') : ENV['CONVOX_CONFIG'] = previous
    FileUtils.rm_rf(dir)
  end

  def create_rack_dir(stack_name, main_tf: true)
    dir = File.join(ENV.fetch('CONVOX_CONFIG'), 'racks', stack_name)
    FileUtils.mkdir_p(File.join(dir, '.terraform'))
    File.write(File.join(dir, 'main.tf'), "module \"system\" {}\n") if main_tf
    dir
  end

  def terraform_resource(type, name, attributes)
    { 'mode' => 'managed', 'type' => type, 'name' => name, 'instances' => [{ 'attributes' => attributes }] }
  end

  # Handles `terraform output -json` and `terraform state pull` from @tf_outputs and
  # @tf_resources.
  def stub_terraform_reads(executor)
    executor.on('/usr/bin/terraform', 'output', '-json') { JSON.generate(@tf_outputs || {}) }
    executor.on('/usr/bin/terraform', 'state', 'pull') do
      JSON.generate('version' => 4, 'resources' => @tf_resources || [], 'outputs' => {})
    end
  end

  def installed_outputs
    { 'api' => { 'sensitive' => true, 'type' => 'string', 'value' => API_URL } }
  end
end
