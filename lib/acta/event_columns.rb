# frozen_string_literal: true

module Acta
  # One boot-time registry, independent of the reloadable Record class.
  class EventColumns
    RESERVED = %w[id uuid event_type event_version stream_type stream_key stream_sequence
                  payload actor_type actor_id source metadata occurred_at recorded_at signature].freeze
    TYPES = {
      string: String,
      text: String,
      integer: Integer,
      boolean: ->(value) { value.equal?(true) || value.equal?(false) }
    }.freeze
    EMPTY = {}.freeze

    def initialize
      @columns = {}
    end

    def register(name, &extractor)
      name = name.to_s
      raise ConfigurationError, "Register event columns before first use" if @columns.frozen?
      raise ConfigurationError, "Invalid event column #{name.inspect}" unless /\A[a-z][a-z0-9_]*\z/.match?(name)
      raise ConfigurationError, "Reserved event column #{name}" if RESERVED.include?(name)
      raise ConfigurationError, "Duplicate event column #{name}" if @columns.key?(name)

      @columns[name] = extractor
    end

    def check_schema!
      @columns.freeze
      return if @columns.empty?

      # Use the current pool's schema cache, including when switching tenants.
      schema = Record.connection_pool.schema_cache.columns_hash(Record.table_name)
      @columns.each_key do |name|
        column = schema.fetch(name) { raise ConfigurationError, "Missing events.#{name}" }
        unless TYPES.key?(column.type)
          raise ConfigurationError, "Unsupported events.#{name} type #{column.type}"
        end
        if Record.type_for_attribute(name).type != column.type
          raise ConfigurationError, "Mismatched type for events.#{name} on this connection"
        end
      end
      schema
    end

    def populate(attributes)
      schema = check_schema!
      return attributes if @columns.empty?

      payload = attributes.fetch(:payload)
      snapshot = nil
      @columns.each do |name, extractor|
        value = if extractor.nil?
          payload[name]
        elsif extractor.arity.zero?
          extractor.call
        else
          extractor.call(snapshot ||= immutable_copy(payload))
        end
        type = schema.fetch(name).type
        unless value.nil? || TYPES.fetch(type) === value
          raise ConfigurationError, "Expected #{type} for events.#{name}"
        end
        attributes[name] = value
      end
      attributes
    end

    # Encode only persisted data. A new nullable column leaves older inputs intact.
    def signed_values(row)
      return EMPTY if @columns.empty?

      @columns.each_key.with_object({}) do |name, result|
        raise ConfigurationError, "Missing events.#{name}" unless row.has_attribute?(name)
        value = row.new_record? ? row.read_attribute_for_database(name) : row.read_attribute_before_type_cast(name)
        next if value.nil?

        result[name] = canonical_value(row, name, value)
      end
    end

    private

    def canonical_value(row, name, value)
      # SQLite returns integer booleans. Reject malformed raw values instead
      # of silently coercing them through Active Record (e.g. "bad" to 0).
      case row.class.type_for_attribute(name).type
      when :boolean
        return true if value == true || value.eql?(1)
        return false if value == false || value.eql?(0)
      when :integer
        return value if value.is_a?(Integer)
      when :text, :string
        return value if value.is_a?(String) && value.encoding != Encoding::BINARY
      end
      raise IntegrityError.new(row, "invalid event column #{name}")
    end

    def immutable_copy(value)
      case value
      when Hash
        value.to_h { |key, item| [ immutable_copy(key), immutable_copy(item) ] }.freeze
      when Array
        value.map { |item| immutable_copy(item) }.freeze
      else
        value.dup.freeze
      end
    end
  end

  EVENT_COLUMNS = EventColumns.new

  def self.event_column(name, &extractor)
    EVENT_COLUMNS.register(name, &extractor)
  end
end
