# frozen_string_literal: true

namespace :acta do
  namespace :integrity do
    desc "Verify all event signatures and stream sequences"
    task verify: :environment do
      counts = Acta::TASK_CONTEXT.run(:verify) { Acta.verify! }
      puts "Verified #{counts[:verified]} events"
    end

    desc "Sign existing events with all writers paused (DRY_RUN=1 for preflight only)"
    task backfill: :environment do
      dry_run = ENV.key?("DRY_RUN")
      abort "Use DRY_RUN=1 or omit DRY_RUN" if dry_run && ENV["DRY_RUN"] != "1"
      scan = nil
      counts = Acta::TASK_CONTEXT.run(:backfill) do
        scan = Acta::Integrity::Scan.new
        scan.backfill!(dry_run:)
      end
      label = dry_run ? "would sign" : "signed"
      puts "Scanned #{counts[:scanned]}, already verified #{counts[:verified]}, #{label} #{counts[:unsigned]}"
    rescue StandardError
      warn "Backfill stopped. New signatures committed: #{scan&.committed || 0}"
      raise
    end
  end
end
