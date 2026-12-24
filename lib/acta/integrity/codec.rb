# frozen_string_literal: true

require "bigdecimal"
require "json"
require "time"

module Acta
  module Integrity
    # v1 signs the database representation, never a hydrated or upcast event.
    # Freeze the ordering and encoding here even if the event schema evolves.
    module Codec
      class UniqueObject < Hash
        def []=(key, value)
          raise JSON::ParserError, "duplicate key" if key?(key)
          super
        end
      end

      module_function

      def message(row, key_id, predecessor)
        occurred = row.occurred_at_for_database
        recorded = row.recorded_at_for_database
        raise IntegrityError.new(row, "invalid timestamps") unless occurred && recorded

        encode([
          "acta.event", "v1", key_id,
          row.uuid, row.event_type, row.event_version,
          row.stream_type, row.stream_key, row.stream_sequence,
          json_value(row.new_record? ? row.payload_for_database : row.payload_before_type_cast),
          row.actor_type, row.actor_id, row.source,
          json_value(row.new_record? ? row.metadata_for_database : row.metadata_before_type_cast),
          occurred.getutc.iso8601(6), recorded.getutc.iso8601(6),
          EVENT_COLUMNS.signed_values(row), predecessor
        ])
      rescue JSON::JSONError, ArgumentError, EncodingError, TypeError, RangeError
        raise IntegrityError.new(row, "cannot encode event"), cause: nil
      end

      def json_value(raw)
        return if raw.nil?
        JSON.parse(raw, decimal_class: BigDecimal, object_class: UniqueObject, allow_duplicate_key: false)
      end

      # JSONB can change whitespace, object order and exponent notation.
      # Keep integers exact and normalize decimal values without a Float round trip.
      def encode(value)
        case value
        when Hash
          "{" + value.keys.sort.map { |key| "#{encode(key)}:#{encode(value.fetch(key))}" }.join(",") + "}"
        when Array
          "[" + value.map { |element| encode(element) }.join(",") + "]"
        when BigDecimal
          # Bound expansion of exponent notation from untrusted stored JSON.
          raise ArgumentError unless value.finite? && value.exponent.abs <= 131_072
          value.frac.zero? ? value.to_i.to_s : value.to_s("F")
        else
          JSON.generate(value)
        end
      end
    end
  end
end
