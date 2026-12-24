# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Acta.event_column", :active_record do
  let(:key) { OpenSSL::PKey.generate_key("ED25519") }
  let(:event_class) do
    stub_const("Moved", Class.new(Acta::Event) do
      stream :item, key: :tenant_id
      attribute :tenant_id, :string
      attribute :workspace_id, :string
    end)
  end

  around do |example|
    original = Acta.integrity
    example.run
  ensure
    Acta.instance_variable_set(:@integrity, original)
    Acta::Record.reset_column_information
  end

  before do
    stub_const("Acta::EVENT_COLUMNS", Acta::EventColumns.new)
    add_column(:tenant_id, :string)
  end

  def add_column(name, type)
    Acta::Record.connection.add_column(:events, name, type)
    Acta::Record.reset_column_information
  end

  def append(workspace = nil)
    event = event_class.new(tenant_id: "acme", workspace_id: workspace)
    Acta.emit(event, actor: Acta::Actor.new(type: "system"))
    Acta::Record.find_by!(uuid: event.uuid)
  end

  it "populates unsigned rows using the serialized payload once" do
    add_column(:workspace_id, :string)
    add_column(:schema_version, :integer)
    Acta.event_column :tenant_id
    Acta.event_column(:workspace_id) { |payload| payload.fetch("workspace_id").upcase }
    Acta.event_column(:schema_version) { 1 }
    expect_any_instance_of(event_class).to receive(:payload_hash).once.and_call_original
    row = append("engineering")
    expect(row).to have_attributes(tenant_id: "acme", workspace_id: "ENGINEERING", schema_version: 1, signature: nil)
    expect(row.payload["workspace_id"]).to eq("engineering")
  end

  it "isolates nested input and rolls back before dispatch on extractor failure" do
    input = { "nested" => [ +"change me" ] }
    Acta.event_column(:tenant_id) { |payload| payload["nested"].first.clear }
    allow_any_instance_of(event_class).to receive(:payload_hash).and_return(input)
    expect(Acta).not_to receive(:dispatch)
    expect { append }.to raise_error(FrozenError)
    expect(input["nested"].first).not_to be_frozen
    expect(Acta::Record.count).to eq(0)
  end

  it "rejects reserved, duplicate, missing and unsupported columns" do
    %i[id uuid stream_sequence payload signature actor_type].each do |name|
      expect { Acta.event_column(name) }.to raise_error(Acta::ConfigurationError)
    end
    Acta.event_column :tenant_id
    expect { Acta.event_column("tenant_id") }.to raise_error(Acta::ConfigurationError)
    Acta.event_column :absent
    expect { append }.to raise_error(Acta::ConfigurationError, /absent/)
    add_column(:absent, :datetime)
    expect { append }.to raise_error(Acta::ConfigurationError, /datetime/)
    expect(Acta::Record.count).to eq(0)
  end

  it "rejects lossy write casts before signing" do
    add_column(:rank, :integer)
    Acta.event_column(:rank) { "bad" }
    Acta.configure_integrity(signing_key: key.private_to_pem)
    expect { append }.to raise_error(Acta::ConfigurationError, /integer/)
    expect(Acta::Record.count).to eq(0)
  end

  it "checks each active pool even after the first write" do
    Acta.event_column :tenant_id
    append
    schema = double(columns_hash: {})
    pool = double(schema_cache: schema)
    allow(Acta::Record).to receive(:connection_pool).and_return(pool)
    expect { Acta::EVENT_COLUMNS.check_schema! }.to raise_error(Acta::ConfigurationError, /tenant_id/)
  end

  it "keeps historical signatures when nullable fields are registered on a later boot" do
    Acta.configure_integrity(signing_key: key.private_to_pem)
    Acta.event_column :tenant_id
    old = append
    signature = old.signature
    expect { Acta.event_column(:extra) }.to raise_error(Acta::ConfigurationError)
    add_column(:workspace_id, :string)
    stub_const("Acta::EVENT_COLUMNS", Acta::EventColumns.new)
    Acta.event_column :workspace_id
    Acta.event_column :tenant_id
    fresh = append("engineering")
    expect(old.reload.signature).to eq(signature)
    expect(Acta.verify![:verified]).to eq(2)
    fresh.update_column(:workspace_id, nil)
    expect { append }.to raise_error(Acta::IntegrityError)
    fresh.update_column(:workspace_id, "engineering")
    old.update_column(:workspace_id, "engineering")
    expect { Acta.verify! }.to raise_error(Acta::IntegrityError, /uuid=#{old.uuid}/)
  end

  it "signs sorted, non-null values including false, zero and empty text" do
    add_column(:hidden, :boolean)
    add_column(:rank, :integer)
    add_column(:description, :text)
    Acta.event_column :tenant_id
    Acta.event_column(:rank) { 0 }
    Acta.event_column(:hidden) { false }
    Acta.event_column(:description) { "" }
    Acta.configure_integrity(signing_key: key.private_to_pem)
    row = append
    bytes = Acta::Integrity::Codec.message(row, "key", nil)
    expect(bytes).to end_with('{"description":"","hidden":false,"rank":0,"tenant_id":"acme"},null]')
    expect(Acta.verify![:verified]).to eq(1)
    Acta::Record.connection.execute("UPDATE events SET rank = 'bad'")
    expect { Acta.verify! }.to raise_error(Acta::IntegrityError)
  end

  it "uses only stored values during offline backfill, verification and replay" do
    Acta.event_column(:tenant_id) { raise "write only" }
    row = Acta::Record.create!(uuid: SecureRandom.uuid, event_type: event_class.name, tenant_id: "historical",
                               payload: { tenant_id: "payload" }, occurred_at: Time.now, recorded_at: Time.now)
    Acta.configure_integrity(signing_key: key.private_to_pem)
    scan = Acta::Integrity::Scan.new
    expect(scan.backfill!(dry_run: true)[:unsigned]).to eq(1)
    expect(row.reload.signature).to be_nil
    scan.backfill!
    expect(scan.backfill![:unsigned]).to eq(0)
    Acta.configure_integrity(verification_keys: [ key.public_to_pem ])
    Acta.rebuild!(verify: true)
    expect(Acta.events.first.tenant_id).to eq("payload")
    row.update_column(:tenant_id, "payload")
    expect { Acta.verify! }.to raise_error(Acta::IntegrityError)
  end
end
