# frozen_string_literal: true

require "rails_helper"

RSpec.describe Acta::Integrity, :active_record do
  let(:key) { OpenSSL::PKey.generate_key("ED25519") }
  let(:actor) { Acta::Actor.new(type: "user", id: 5, metadata: { z: 1, a: [ nil, true ] }) }
  let(:streamed) do
    stub_const("AccountChanged", Class.new(Acta::Event) do
      stream :account, key: :number
      attribute :number, :integer
      attribute :note, :string
    end)
  end
  let(:plain) { stub_const("Ping", Class.new(Acta::Event)) }

  around do |example|
    original = Acta.integrity
    Acta.configure_integrity(signing_key: key.private_to_pem)
    example.run
  ensure
    Acta.instance_variable_set(:@integrity, original)
    Acta.reset_handlers!
  end

  def append(number = 1, **options)
    event = streamed.new(number:, note: "original")
    Acta.emit(event, actor:, **options)
    Acta::Record.find_by!(uuid: event.uuid)
  end

  def ping
    event = Acta.emit(plain.new, actor:)
    Acta::Record.find_by!(uuid: event.uuid)
  end

  it "checks the RFC 8032 test 1 vector and freezes the v1 signing input" do
    seed = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
    test_key = OpenSSL::PKey.read([ "302e020100300506032b657004220420#{seed}" ].pack("H*"))
    expect(test_key.sign(nil, "").unpack1("H*")).to eq(
      "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e06522490155" \
      "5fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"
    )
    signer = Acta.configure_integrity(signing_key: test_key.private_to_pem)
    time = Time.iso8601("2026-01-02T04:04:05.123456789+01:00")
    row = Acta::Record.new(
      uuid: "abc", event_type: "Article", payload: { z: 2**62, a: [ { x: "λ", b: 0.25 }, nil ] },
      actor_id: 7, occurred_at: time, recorded_at: time
    )
    id = "06e3fd8fda29bb60ab59557de61edb0aecdb231134be30e75b455f8e1b792fa9"
    expected = %(["acta.event","v1","#{id}","abc","Article",1,null,null,null,) +
               %({"a":[{"b":0.25,"x":"λ"},null],"z":4611686018427387904},null,"7",null,null,) +
               %("2026-01-02T03:04:05.123456Z","2026-01-02T03:04:05.123456Z",{},null])
    expect(Acta::Integrity::Codec.message(row, id, nil)).to eq(expected)
    row.signature = signer.sign(row, nil)
    expect(row.signature).to eq("v1.#{id}.#{Base64.urlsafe_encode64(test_key.sign(nil, expected), padding: false)}")
    row.save!
    expect(Acta.verify![:verified]).to eq(1)
  end

  it "refuses missing, malformed, public-only and non-Ed25519 signing keys" do
    [ nil, "", "secret", key.public_to_pem, OpenSSL::PKey.generate_key("X25519").private_to_pem ].each do |bad|
      expect { Acta.configure_integrity(signing_key: bad) }.to raise_error(Acta::ConfigurationError)
    end
    expect { Acta.configure_integrity(verification_keys: []) }.to raise_error(Acta::ConfigurationError)
  end

  it "keeps unrelated and unstreamed events independent and binds the entire predecessor signature" do
    first = append
    other = append(2)
    one = ping
    second = append
    ping
    expect(Acta.verify!).to include(verified: 5)
    expect(Acta.verify_stream!(type: :account, key: 1)).to include(verified: 2)
    expect(Acta.integrity).to be_a(Acta::Integrity::Signer)
    Acta.integrity.verify!(second, first.signature)
    Acta.integrity.verify!(one, nil)
    expect { Acta.integrity.verify!(second, other.signature) }.to raise_error(Acta::IntegrityError)
    other.update_column(:actor_id, "99")
    expect { Acta.verify! }.to raise_error(Acta::IntegrityError, /uuid=#{other.uuid}/)
    expect(Acta.verify_stream!(type: :account, key: 1)).to include(verified: 2)
  end

  it "supports rotation, public-only verification and removal of trust" do
    first = append
    newer = OpenSSL::PKey.generate_key("ED25519")
    Acta.configure_integrity(signing_key: newer.private_to_pem, verification_keys: [ key.public_to_pem ])
    second = append
    expect(second.signature.split(".")[1]).not_to eq(first.signature.split(".")[1])
    Acta.configure_integrity(verification_keys: [ newer.public_to_pem, key.public_to_pem ])
    expect(Acta.verify![:verified]).to eq(2)
    expect { ping }.to raise_error(Acta::ConfigurationError)
    Acta.configure_integrity(verification_keys: [ newer.public_to_pem ])
    expect { Acta.verify! }.to raise_error(Acta::IntegrityError, /unknown verification key/)
  end

  it "verifies historical data without event classes, decryption or upcasting" do
    append
    hide_const("AccountChanged")
    expect(Acta::Upcaster).not_to receive(:upcast)
    expect(Acta.verify![:verified]).to eq(1)
  end

  it "rejects header mutations, unsigned rows and invalid signature bytes" do
    row = ping
    signature = row.signature
    [ nil, "", signature.sub("v1", "v2"), signature + "=", signature.reverse, signature.sub(/\.[^.]+\z/, ".#{'A' * 86}") ].each do |bad|
      row.update_column(:signature, bad)
      expect { Acta.verify! }.to raise_error(Acta::IntegrityError)
    end
  end

  it "rejects changes to each signed field" do
    row = append
    { uuid: SecureRandom.uuid, event_type: "Other", event_version: 2, stream_type: "other",
      stream_key: "2", stream_sequence: 2, payload: { "different" => 1 }, actor_type: "admin",
      actor_id: "other", source: "api", metadata: {}, occurred_at: 1.day.ago, recorded_at: 1.hour.ago }.each do |field, value|
      original = row[field]
      row.update_column(field, value)
      expect { Acta.verify! }.to raise_error(Acta::IntegrityError)
      row.update_column(field, original)
    end
    expect(Acta.verify![:verified]).to eq(1)
  end

  it "rejects stale writes and refuses to extend an edited head" do
    head = append(1, if_version: 0)
    expect { append(1, if_version: 0) }.to raise_error(Acta::VersionConflict)
    head.update_column(:payload, { "note" => "sensitive" })
    expect { append }.to raise_error(Acta::IntegrityError, /invalid signature/)
    expect(Acta::Record.count).to eq(1)
  end

  it "requires complete stream identities and refuses to append to unsigned history" do
    expect { append(nil) }.to raise_error(ArgumentError, /stream type and key/)
    append.update_column(:signature, nil)
    expect { append }.to raise_error(Acta::IntegrityError, /unsigned event/)
    Acta::Integrity::Scan.new.backfill!
    append
    expect(Acta.verify![:verified]).to eq(2)
  end

  it "normalizes JSON object order while preserving large integers and array order" do
    row = append
    reordered = { "a" => [ nil, true ], "z" => 1 }
    row.update_column(:metadata, reordered)
    expect(Acta.verify![:verified]).to eq(1)
    row.update_column(:metadata, reordered.merge("a" => [ true, nil ]))
    expect { Acta.verify! }.to raise_error(Acta::IntegrityError)
    expect(Acta::Integrity::Codec.encode(2**62)).not_to eq(Acta::Integrity::Codec.encode(2**62 + 1))
  end

  it "rejects a missing predecessor but accepts a valid truncated prefix" do
    append
    second = append
    third = append
    third.delete
    expect(Acta.verify![:verified]).to eq(2)
    append
    second.delete
    expect { Acta.verify! }.to raise_error(Acta::IntegrityError, /non-contiguous/)
    expect { append }.to raise_error(Acta::IntegrityError, /predecessor/)
  end

  it "checks only the head on append and the entire stream on demand" do
    first = append
    append
    first.update_column(:metadata, nil)
    append
    expect { Acta.verify! }.to raise_error(Acta::IntegrityError, /uuid=#{first.uuid}/)
  end

  it "rolls back failed signing and projection writes without dispatching subscribers" do
    handler = Class.new(Acta::Handler)
    handler.on(streamed) { raise "should never dispatch" }
    allow(Acta.integrity).to receive(:sign).and_raise(OpenSSL::PKey::PKeyError)
    expect { append }.to raise_error(OpenSSL::PKey::PKeyError)
    allow(Acta.integrity).to receive(:sign).and_call_original
    Class.new(Acta::Projection).on(streamed) { raise "rollback" }
    expect { append }.to raise_error(Acta::ProjectionError)
    expect(Acta::Record.count).to eq(0)
  end

  it "verifies before truncating any projections and replays a valid snapshot" do
    row = append
    state = [ "before" ]
    projection = Class.new(Acta::Projection)
    projection.define_singleton_method(:truncate!) { state.clear }
    projection.on(streamed) { |event| state << event.note }
    row.update_column(:event_version, 5)
    expect { Acta.rebuild!(verify: true) }.to raise_error(Acta::IntegrityError)
    expect(state).to eq([ "before" ])
    row.update_column(:event_version, 1)
    Acta.rebuild!(verify: true)
    expect(state).to eq([ "original" ])
  end
end
