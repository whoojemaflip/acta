# frozen_string_literal: true

require "rails_helper"

RSpec.describe Acta::Integrity::Scan, :active_record do
  let(:key) { OpenSSL::PKey.generate_key("ED25519") }
  let(:scan) { described_class.new(batch_size: 2) }

  around do |example|
    original = Acta.integrity
    Acta.configure_integrity(signing_key: key.private_to_pem)
    example.run
  ensure
    Acta.instance_variable_set(:@integrity, original)
  end

  def legacy(sequence = nil, stream: "42")
    Acta::Record.create!(
      uuid: SecureRandom.uuid, event_type: "Legacy::Retired", event_version: 8,
      stream_type: sequence && "book", stream_key: sequence && stream, stream_sequence: sequence,
      occurred_at: 3.years.ago, recorded_at: 2.years.ago, payload: { "title" => "λ" }
    )
  end

  it "handles empty databases and legacy rows in sequence order across batch boundaries" do
    expect(scan.backfill!).to include(scanned: 0)
    legacy(3)
    legacy(1, stream: "99")
    legacy(1)
    legacy(2)
    3.times { legacy }
    before = Acta::Record.order(:id).map(&:attributes)
    expect(Acta).not_to receive(:dispatch)
    expect(Acta::Upcaster).not_to receive(:upcast)
    expect(scan.backfill!(dry_run: true)).to eq(scanned: 7, verified: 0, unsigned: 7)
    expect(Acta::Record.order(:id).map(&:attributes)).to eq(before)
    expect(scan.backfill![:unsigned]).to eq(7)
    expect(scan.committed).to eq(7)
    signed = Acta::Record.order(:id).map(&:attributes)
    expect(signed.map { |row| row.merge("signature" => nil) }).to eq(before)
    expect(Acta.verify![:verified]).to eq(7)
    expect(scan.backfill![:unsigned]).to eq(0)
    expect(Acta::Record.order(:id).map(&:attributes)).to eq(signed)
  end

  it "verifies every signed prefix before updating any row" do
    first = legacy(1)
    scan.backfill!
    tail = legacy(2)
    scan.backfill!
    first.update_column(:signature, nil)
    expect { scan.backfill! }.to raise_error(Acta::IntegrityError, /unsigned gap/)
    expect(first.reload.signature).to be_nil
    expect(tail.reload.signature).to be_present
  end

  it "rejects malformed or modified history without repairing it" do
    unsigned = legacy(1)
    broken = legacy
    broken.update_column(:signature, "")
    expect { scan.backfill! }.to raise_error(Acta::IntegrityError, /invalid signature format/)
    expect(unsigned.reload.signature).to be_nil
    broken.update_column(:signature, nil)
    scan.backfill!
    broken.update_column(:payload, {})
    expect { scan.backfill! }.to raise_error(Acta::IntegrityError, /invalid signature/)
  end

  it "rejects ambiguous stream identities, missing sequences and missing verification keys" do
    malformed = legacy(2, stream: nil)
    expect { scan.backfill! }.to raise_error(Acta::IntegrityError, /incomplete stream/)
    malformed.update_column(:stream_key, "2")
    expect { scan.backfill! }.to raise_error(Acta::IntegrityError, /non-contiguous/)
    malformed.update_column(:stream_sequence, 1)
    scan.backfill!
    Acta.configure_integrity(signing_key: OpenSSL::PKey.generate_key("ED25519").private_to_pem)
    expect { described_class.new.backfill! }.to raise_error(Acta::IntegrityError, /unknown verification key/)
    Acta.configure_integrity(verification_keys: [ key.public_to_pem ])
    expect { described_class.new.backfill! }.to raise_error(Acta::ConfigurationError)
  end

  it "rolls back a contested batch and resumes without rewriting the committed prefix" do
    rows = (1..5).map { |i| legacy(i) }
    allow(scan).to receive(:write_signature!).and_wrap_original do |write, row, signature|
      Acta::Record.where(id: row.id).update_all(signature: "changed") if row.stream_sequence == 4
      write.call(row, signature)
    end
    expect { scan.backfill! }.to raise_error(Acta::IntegrityError, /row changed/)
    expect(scan.committed).to eq(2)
    prefix = rows.first(2).map { |row| row.reload.signature }
    expect(prefix).to all(be_present)
    expect(Acta::Record.where(signature: nil).count).to eq(3)
    expect(described_class.new(batch_size: 1).backfill!).to eq(scanned: 5, verified: 2, unsigned: 3)
    expect(rows.first(2).map { |row| row.reload.signature }).to eq(prefix)
    expect(Acta.verify![:verified]).to eq(5)
  end
end
