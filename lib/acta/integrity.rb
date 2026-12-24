# frozen_string_literal: true

require_relative "integrity/signer"
require_relative "integrity/scan"

module Acta
  class << self
    attr_reader :integrity

    def configure_integrity(**settings)
      @integrity = Integrity::Signer.new(**settings)
    end

    def verify!
      Integrity.snapshot { Integrity::Scan.new.verify! }
    end

    def verify_stream!(type:, key:)
      raise ArgumentError, "Expected stream type and key" if type.nil? || key.nil?
      Integrity.snapshot do
        Integrity::Scan.new.verify!(Record.where(stream_type: type.to_s, stream_key: key))
      end
    end
  end

  module Integrity
    module_function

    def check_schema!
      unless Record.column_names.include?("signature")
        raise ConfigurationError, "Missing events.signature. Run the acta:integrity migration first."
      end
    end

    # A verified rebuild must replay the very snapshot it checked.
    def snapshot(&block)
      Record.uncached do
        connection = Record.connection
        if connection.adapter_name != "PostgreSQL"
          Record.transaction(&block)
        elsif !connection.transaction_open?
          Record.transaction(isolation: :repeatable_read, &block)
        elsif [ "repeatable read", "serializable" ].include?(connection.select_value("SHOW transaction_isolation"))
          yield
        else
          raise ConfigurationError, "Verification needs a repeatable read or serializable transaction"
        end
      end
    end

    # Local append check only. Full verification walks each chain from genesis.
    def verified_head(signer, type, key)
      head, previous = Record.where(stream_type: type, stream_key: key)
                            .reorder(Record.arel_table[:stream_sequence].desc.nulls_first).limit(2).to_a
      return unless head
      if previous
        unless previous.stream_sequence&.positive? && previous.stream_sequence + 1 == head.stream_sequence && previous.signature.present?
          raise IntegrityError.new(head, "missing or invalid predecessor")
        end
      elsif head.stream_sequence != 1
        raise IntegrityError.new(head, "missing predecessor")
      end
      signer.verify!(head, previous&.signature)
      head
    end
  end
end
