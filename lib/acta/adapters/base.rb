# frozen_string_literal: true

module Acta
  module Adapters
    class Base
      def install_schema(connection, table_name: :events)
        uuid_type = uuid_column_type
        json_type = json_column_type

        connection.create_table(table_name) do |t|
          t.send(uuid_type, :uuid, null: false)
          t.string  :event_type, null: false
          t.integer :event_version, null: false, default: 1

          t.string  :stream_type
          t.string  :stream_key
          t.integer :stream_sequence

          t.send(json_type, :payload, null: false)

          t.string :actor_type
          t.string :actor_id
          t.string :source
          t.send(json_type, :metadata)

          t.text :signature
          t.datetime :occurred_at, null: false
          t.datetime :recorded_at, null: false
        end

        connection.add_index table_name, :uuid, unique: true
        connection.add_index table_name,
                             [ :stream_type, :stream_key, :stream_sequence ],
                             unique: true,
                             where: "stream_type IS NOT NULL",
                             name: "index_events_on_stream_identity"
        connection.add_index table_name, :event_type
        connection.add_index table_name, [ :actor_type, :actor_id ]
        connection.add_index table_name, :source
        connection.add_index table_name, :occurred_at
      end

      def uuid_column_type
        :string
      end

      def json_column_type
        :json
      end

      def insert_event(attributes, if_version: nil)
        signer = Acta.integrity
        if signer
          signer.require_writer!
          Integrity.check_schema!
        end

        stream_type, stream_key = attributes.values_at(:stream_type, :stream_key)
        if stream_type && stream_key
          insert_streamed(attributes, stream_type:, stream_key:, signer:, if_version:)
        else
          raise ArgumentError, "if_version requires the event to declare a stream" unless if_version.nil?
          if signer && (stream_type || stream_key)
            raise ArgumentError, "Signed streams require both stream type and key"
          end
          persist(attributes, signer, nil)
        end
      end

      def fetch_records
        Acta::Record.order(:id)
      end

      private

      def persist(attributes, signer, predecessor)
        row = Acta::Record.new(**attributes)
        row.signature = signer.sign(row, predecessor) if signer
        row.save!
        row
      end

      def insert_streamed(attributes, stream_type:, stream_key:, signer:, if_version:)
        sequence = nil
        Acta::Record.transaction(requires_new: true) do
          acquire_stream_lock(stream_type, stream_key)
          if signer
            head = Integrity.verified_head(signer, stream_type, stream_key)
            sequence = head ? head.stream_sequence + 1 : 1
          else
            sequence = compute_next_sequence(stream_type, stream_key)
          end
          unless if_version.nil? || if_version == sequence - 1
            raise VersionConflict.new(stream_type:, stream_key:, expected_version: if_version, actual_version: sequence - 1)
          end

          persist(attributes.merge(stream_sequence: sequence), signer, head&.signature)
        end
      rescue ActiveRecord::RecordNotUnique => e
        raise unless stream_conflict?(e)

        actual = current_stream_max(stream_type, stream_key) || 0
        raise VersionConflict.new(stream_type:, stream_key:, expected_version: if_version || sequence, actual_version: actual)
      end

      def acquire_stream_lock(stream_type, stream_key)
        # SQLite serializes writers. PostgreSQL takes a per-stream lock.
      end

      def compute_next_sequence(stream_type, stream_key)
        (current_stream_max(stream_type, stream_key) || 0) + 1
      end

      def current_stream_max(stream_type, stream_key)
        Acta::Record
          .where(stream_type:, stream_key:)
          .maximum(:stream_sequence)
      end

      def stream_conflict?(error)
        message = error.message
        message.include?("stream_sequence") ||
          message.include?("index_events_on_stream_identity")
      end
    end
  end
end
