# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Event store configuration" do
  around do |example|
    record, events_record = Acta::Record, Acta::EventsRecord
    example.run
  ensure
    Acta.send(:remove_const, :Record)
    Acta.send(:remove_const, :EventsRecord)
    Acta.const_set(:EventsRecord, events_record)
    Acta.const_set(:Record, record)
    Acta.reset_adapter!
  end

  it "shares the application pool and supports class reloading" do
    parent = stub_const("AppRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
    Acta.event_record_base = parent
    expect(Acta.event_record_base).to eq(parent)
    expect(Acta::Record.connection_pool).to equal(parent.connection_pool)
    expect(Acta::Record.superclass).to eq(Acta::EventsRecord)
    expect(Acta::Record.table_name).to eq("events")
    current = Acta::Record
    Acta.event_record_base = parent
    expect(Acta::Record).to equal(current)
    expect { Acta.event_record_base = current }.to raise_error(ArgumentError)
    replacement = Class.new(ActiveRecord::Base) { self.abstract_class = true }
    Acta.event_record_base = replacement
    expect(Acta::Record).to be < replacement
    Acta.event_record_base = ActiveRecord::Base
    expect(Acta.event_record_base).to eq(ActiveRecord::Base)
  end

  it "retains the deprecated entry point" do
    parent = Class.new(ActiveRecord::Base) { self.abstract_class = true }
    expect { Acta.set_events_record_parent!(parent) }.to output(/event_record_base/).to_stderr
    expect(Acta::Record).to be < parent
  end
end

RSpec.describe "Acta.around_task" do
  before { stub_const("Acta::TASK_CONTEXT", Acta::TaskContext.new) }

  def run_task(&work)
    Acta::TASK_CONTEXT.run(:verify, &work)
  end

  it "runs directly without a wrapper" do
    expect(run_task { :ok }).to eq(:ok)
  end

  it "returns the operation's value after the wrapper exits" do
    calls = []
    Acta.around_task do |operation, task|
      calls << operation
      task.call
      calls << :cleanup
    end
    expect(run_task { calls << :verify_rows; 123 }).to eq(123)
    expect(calls).to eq(%i[verify verify_rows cleanup])
  end

  it "rejects skipped or deferred work" do
    delayed = nil
    Acta.around_task { |_, task| delayed = task }
    expect { run_task { raise "unexpected" } }.to raise_error(Acta::ConfigurationError)
    expect { delayed.call }.to raise_error(Acta::ConfigurationError)
  end

  it "prevents duplicate execution" do
    count = 0
    Acta.around_task { |_, task| 2.times { task.call } }
    expect { run_task { count += 1 } }.to raise_error(Acta::ConfigurationError)
    expect(count).to eq(1)
  end

  it "propagates errors even when the host swallows them" do
    Acta.around_task do |_, task|
      task.call
    rescue StandardError
      nil
    end
    expect { run_task { raise "broken" } }.to raise_error("broken")
  end

  it "propagates teardown errors and rejects duplicate registration" do
    Acta.around_task do |_, task|
      task.call
      raise "cleanup"
    end
    expect { run_task { 1 } }.to raise_error("cleanup")
    expect { Acta.around_task { } }.to raise_error(Acta::ConfigurationError)
  end
end
