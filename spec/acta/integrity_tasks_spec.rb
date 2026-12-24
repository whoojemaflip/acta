# frozen_string_literal: true

require "rails_helper"
require "open3"
require "tmpdir"

RSpec.describe "acta:integrity tasks" do
  it "boots a Rails host and runs each task once, including dry run and failures" do
    # Use a separate app so initialized Rails state cannot leak into the gem specs.
    script = <<~'RUBY'
      require "rails"
      require "active_record/railtie"
      require "acta"
      class Host < Rails::Application
        config.root = ENV.fetch("HOST_ROOT")
        config.eager_load = false
        config.logger = Logger.new(IO::NULL)
        config.acta.signing_key = OpenSSL::PKey.generate_key("ED25519").private_to_pem
      end
      Host.initialize!
      Host.load_tasks
      Acta::Schema.install(Acta::Record.connection)
      row = Acta::Record.create!(uuid: SecureRandom.uuid, event_type: "Old", payload: {},
                                  occurred_at: Time.now, recorded_at: Time.now)
      backfill = Rake::Task["acta:integrity:backfill"]
      verify = Rake::Task["acta:integrity:verify"]
      contexts = []
      Acta.around_task do |operation, task|
        abort "Nested task" if Thread.current[:wrapped]
        contexts << operation
        Thread.current[:wrapped] = true
        task.call
      ensure
        Thread.current[:wrapped] = false
      end
      Acta::Integrity::Scan.prepend(Module.new do
        def initialize(...)
          abort "Late wrapper" unless Thread.current[:wrapped]
          super
        end
      end)
      ENV["DRY_RUN"] = "1"
      backfill.invoke
      abort "Unexpected write" if row.reload.signature
      ENV.delete("DRY_RUN")
      backfill.reenable
      backfill.invoke
      verify.invoke
      row.update_column(:signature, nil)
      verify.reenable
      begin
        verify.invoke
        abort "Missing signature accepted"
      rescue Acta::IntegrityError
        puts "Rejected unsigned event"
      end
      abort "Wrong task context" unless contexts == %i[backfill backfill verify verify]
      abort "Leaked context" if Thread.current[:wrapped]
    RUBY
    Dir.mktmpdir do |root|
      env = { "HOST_ROOT" => root, "DATABASE_URL" => "sqlite3::memory:" }
      output, errors, status = Open3.capture3(env, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, errors
      expect(output.lines.map(&:strip)).to eq([
        "Scanned 1, already verified 0, would sign 1",
        "Scanned 1, already verified 0, signed 1",
        "Verified 1 events",
        "Rejected unsigned event"
      ])
    end
  end
end
