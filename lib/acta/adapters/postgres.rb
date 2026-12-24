# frozen_string_literal: true

module Acta
  module Adapters
    class Postgres < Base
      def uuid_column_type
        :uuid
      end

      def json_column_type
        :jsonb
      end

      private

      def acquire_stream_lock(stream_type, stream_key)
        key = "#{stream_type}:#{stream_key}"
        Acta::Record.connection.execute(
          "SELECT pg_advisory_xact_lock(hashtext(#{Acta::Record.connection.quote(key)}))"
        )
      end
    end
  end
end
