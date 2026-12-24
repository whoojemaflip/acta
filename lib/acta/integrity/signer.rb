# frozen_string_literal: true

require "openssl"
require "base64"
require_relative "codec"

module Acta
  module Integrity
    class Signer
      FORMAT = /\Av1\.([0-9a-f]{64})\.([A-Za-z0-9_-]{86})\z/
      UNSET = Object.new.freeze

      def initialize(signing_key: UNSET, verification_keys: UNSET)
        @keys = {}
        unless verification_keys.equal?(UNSET)
          unless verification_keys.is_a?(Array) && verification_keys.any?
            raise ConfigurationError, "verification_keys must be a non-empty array of Ed25519 public keys"
          end
          verification_keys.each { |key| register(read_key(key)) }
        end
        unless signing_key.equal?(UNSET)
          @private_key = read_key(signing_key)
          @key_id = register(@private_key)
          # Also catches a public key supplied as a signing key.
          @private_key.sign(nil, "acta.boot")
        end
        raise ConfigurationError, "No Acta integrity keys configured" if @keys.empty?
        @keys.freeze
      rescue OpenSSL::OpenSSLError, ArgumentError, TypeError
        raise ConfigurationError, "Invalid Acta Ed25519 key", cause: nil
      end

      def require_writer!
        raise ConfigurationError, "Acta signing requires a private key" unless @private_key
      end

      def sign(row, predecessor)
        require_writer!
        bytes = @private_key.sign(nil, Codec.message(row, @key_id, predecessor))
        "v1.#{@key_id}.#{Base64.urlsafe_encode64(bytes, padding: false)}"
      rescue OpenSSL::OpenSSLError
        raise IntegrityError.new(row, "signing failed"), cause: nil
      end

      def verify!(row, predecessor)
        raise IntegrityError.new(row, "unsigned event") if row.signature.nil?
        match = FORMAT.match(row.signature)
        raise IntegrityError.new(row, "invalid signature format or version") unless match

        key_id, encoded = match.captures
        key = @keys.fetch(key_id) { raise IntegrityError.new(row, "unknown verification key") }
        bytes = Base64.urlsafe_decode64(encoded)
        unless Base64.urlsafe_encode64(bytes, padding: false) == encoded &&
               key.verify(nil, bytes, Codec.message(row, key_id, predecessor))
          raise IntegrityError.new(row, "invalid signature")
        end
      rescue OpenSSL::OpenSSLError, ArgumentError
        raise IntegrityError.new(row, "invalid signature"), cause: nil
      end

      private

      def read_key(value)
        raise ConfigurationError, "Expected an Ed25519 PEM key" unless value.is_a?(String)
        key = OpenSSL::PKey.read(value, "")
        raise ConfigurationError, "Expected an Ed25519 key" unless key.oid == "ED25519"
        key
      end

      def register(key)
        der = key.public_to_der
        id = OpenSSL::Digest::SHA256.hexdigest(der)
        @keys[id] = OpenSSL::PKey.read(der)
        id
      end
    end
  end
end
