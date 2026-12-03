# frozen_string_literal: true

require 'spec_helper'

RSpec.describe ConvoxInstaller::Runner do
  let(:command) { :install }
  let(:context) { build_context(command: command) }
  let(:runner) { context.runner }

  def result_event
    events(context).find { |e| e['event'] == 'result' }
  end

  it 'runs a step and reports it' do
    value = runner.step('make_thing', 'Make the thing') do |s|
      s.info(id: 7)
      42
    end
    expect(value).to eq 42
    expect(events(context).map { |e| e.slice('event', 'step', 'status') }).to eq [
      { 'event' => 'step', 'step' => 'make_thing', 'status' => 'started' },
      { 'event' => 'step', 'step' => 'make_thing', 'status' => 'done' }
    ]
    expect(events(context).last).to include('description' => 'Make the thing', 'id' => 7)
  end

  it 'skips a step that is already done' do
    ran = false
    runner.step('thing', check: -> { true }) { ran = true }
    expect(ran).to be false
    expect(events(context).last).to include('status' => 'skipped', 'state' => 'present')
  end

  it 'turns other errors into StepFailed with the step name and a next step' do
    expect { runner.step('thing') { raise 'disk full' } }.to raise_error(ConvoxInstaller::StepFailed) do |error|
      expect(error.message).to eq 'Step thing failed: disk full'
      expect(error.step).to eq 'thing'
    end
    expect(events(context).last).to include('status' => 'failed')
  end

  it 'keeps the type of installer errors' do
    expect { runner.step('thing') { raise ConvoxInstaller::PreconditionFailed, 'no' } }
      .to raise_error(ConvoxInstaller::PreconditionFailed)
  end

  describe '#finish' do
    it 'reports success' do
      runner.step('one') { nil }
      runner.add_output(:domain, 'web.app.example.convox.cloud')
      expect(runner.finish).to eq 0
      expect(result_event).to include('command' => 'install', 'status' => 'succeeded', 'exit_code' => 0,
                                      'outputs' => { 'domain' => 'web.app.example.convox.cloud' },
                                      'steps' => [{ 'step' => 'one', 'status' => 'done' }])
    end

    {
      ConvoxInstaller::MissingInput.new('Missing settings: x.', missing: ['x']) => [2, 'missing_input'],
      ConvoxInstaller::PreconditionFailed.new('no aws') => [3, 'precondition_failed'],
      ConvoxInstaller::StepFailed.new('boom') => [4, 'step_failed'],
      ConvoxInstaller::Cancelled.new('no') => [5, 'cancelled'],
      Interrupt.new => [130, 'interrupted'],
      RuntimeError.new('bug') => [1, 'unexpected_error']
    }.each do |error, (code, type)|
      it "exits #{code} for #{error.class.name.split('::').last}" do
        expect(runner.finish(error)).to eq code
        expect(result_event['error']).to include('type' => type)
        expect(result_event['exit_code']).to eq code
      end
    end

    it 'includes the missing settings and the next step' do
      error = ConvoxInstaller::MissingInput.new('Missing settings: x.', missing: ['x'], next_step: 'Pass --x VALUE.')
      runner.finish(error)
      expect(result_event['error']).to include('missing' => ['x'], 'next_step' => 'Pass --x VALUE.')
      expect(human_output(context)).to include 'Next: Pass --x VALUE.'
    end

    it 'masks secrets in the result' do
      context.masker.add('very-secret-value')
      runner.add_output(:password, 'very-secret-value')
      runner.finish
      expect(result_event['outputs']).to eq('password' => '[hidden]')
    end

    it 'only reports once' do
      runner.finish
      runner.finish
      expect(events(context).count { |e| e['event'] == 'result' }).to eq 1
    end
  end

  context 'when planning' do
    let(:command) { :plan }

    it 'stops a step at its first change and reports it as pending' do
      changed = false
      runner.step('thing') do |s|
        s.plan!(action: 'create', reason: 'it does not exist')
        changed = true
      end
      expect(changed).to be false
      expect(events(context).last).to include('status' => 'pending', 'action' => 'create', 'state' => 'missing')
    end

    it 'runs read-only steps' do
      ran = false
      runner.step('check_thing') { ran = true }
      expect(ran).to be true
      expect(events(context).last).to include('status' => 'done')
    end

    it 'does not run steps that change things without calling plan!' do
      runner.step('custom', run_in_dry_run: false) { raise 'must not run' }
      expect(events(context).last).to include('status' => 'pending', 'action' => 'run')
      runner.step('custom_with_check', check: -> { false }) { raise 'must not run' }
      expect(events(context).last).to include('status' => 'pending', 'action' => 'run')
      runner.step('custom_done', check: -> { true }, run_in_dry_run: false) { raise 'must not run' }
      expect(events(context).last).to include('status' => 'skipped')
    end

    it 'lists the pending steps in the result' do
      runner.step('done_thing', check: -> { true })
      runner.step('todo', check: -> { false })
      runner.finish
      expect(result_event).to include('status' => 'succeeded', 'pending' => ['todo'], 'changes_pending' => true)
    end

    it 'exits 0 when a later step needs something that does not exist yet' do
      error = ConvoxInstaller::NotYetAvailable.new('aws_db_instance.rds_database is not available yet.')
      expect { runner.step('database_url') { raise error } }.to raise_error(ConvoxInstaller::NotYetAvailable)
      expect(runner.finish(error)).to eq 0
      expect(result_event['stopped_early']).to eq('step' => 'database_url',
                                                  'reason' => 'aws_db_instance.rds_database is not available yet.')
    end
  end
end
