# frozen_string_literal: true

module Acta
  module Integrity
    # A scan keeps just one batch and the last link. The same traversal is
    # used for strict verification, backfill preflight and the write pass.
    class Scan
      ORDER = %i[stream_type stream_key stream_sequence id].freeze
      UNSTREAMED = { stream_type: nil, stream_key: nil, stream_sequence: nil }.freeze
      Link = Data.define(:type, :key, :sequence, :signature, :backfilled)

      attr_reader :committed

      def initialize(batch_size: 500)
        raise ArgumentError, "Expected a positive batch size" unless batch_size.is_a?(Integer) && batch_size.positive?
        @signer = Acta.integrity || raise(ConfigurationError, "Configure Acta integrity keys first")
        Integrity.check_schema!
        EVENT_COLUMNS.check_schema!
        @batch_size = batch_size
        @committed = 0
      end

      def verify!(scope = Record.all)
        scan(scope, :verify)
      end

      # Offline adoption only. Stop every writer before starting preflight.
      def backfill!(dry_run: false)
        @committed = 0
        @signer.require_writer!
        Record.uncached do
          counts = scan(Record.all, :preflight)
          return counts if dry_run || counts[:unsigned].zero?

          counts = scan(Record.all, :write)
          Acta.verify!
          counts
        end
      end

      private

      def scan(scope, mode)
        counts = { scanned: 0, verified: 0, unsigned: 0 }
        @previous = nil
        each_batch(scope) do |rows|
          if mode == :write
            Record.transaction(requires_new: true) do
              rows.each { |row| visit(row, mode, counts) }
            end
            @committed = counts[:unsigned]
          else
            rows.each { |row| visit(row, mode, counts) }
          end
        end
        counts
      end

      def visit(row, mode, counts)
        predecessor = predecessor_for(row)
        signature = row.signature
        backfilled = signature.nil? && mode != :verify
        if backfilled
          signature = @signer.sign(row, predecessor&.signature)
          write_signature!(row, signature) if mode == :write
          counts[:unsigned] += 1
        else
          if predecessor&.backfilled
            raise IntegrityError.new(row, "signed event follows an unsigned gap")
          end
          @signer.verify!(row, predecessor&.signature)
          counts[:verified] += 1
        end
        counts[:scanned] += 1
        @previous = Link.new(row.stream_type, row.stream_key, row.stream_sequence, signature, backfilled) if row.stream_type
      end

      def predecessor_for(row)
        return unless row.stream_type
        if @previous && @previous.type == row.stream_type && @previous.key == row.stream_key
          return @previous if row.stream_sequence == @previous.sequence + 1
        elsif row.stream_sequence == 1
          return nil
        end
        raise IntegrityError.new(row, "non-contiguous stream sequence")
      end

      def write_signature!(row, signature)
        updated = Record.where(id: row.id, signature: nil).update_all(signature:)
        raise IntegrityError.new(row, "row changed during backfill") unless updated == 1
      end

      def each_batch(scope, &block)
        streamed = scope.where.not(stream_type: nil).where.not(stream_key: nil).where.not(stream_sequence: nil)
        unstreamed = scope.where(UNSTREAMED)
        partial = scope.where.not(UNSTREAMED).where(
          "stream_type IS NULL OR stream_key IS NULL OR stream_sequence IS NULL"
        ).first
        raise IntegrityError.new(partial, "incomplete stream identity") if partial

        ordered = streamed.reorder(*ORDER).limit(@batch_size)
        page = ordered
        loop do
          rows = page.to_a
          break if rows.empty?
          yield rows
          cursor = ORDER.map { |field| rows.last.public_send(field) }
          page = ordered.where("(stream_type, stream_key, stream_sequence, id) > (?, ?, ?, ?)", *cursor)
        end
        unstreamed.find_in_batches(batch_size: @batch_size, &block)
      end
    end
  end
end
