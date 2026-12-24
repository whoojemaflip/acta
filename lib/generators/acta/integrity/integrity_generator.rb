# frozen_string_literal: true

require_relative "../install/install_generator"

module Acta
  module Generators
    class IntegrityGenerator < InstallGenerator
      source_root File.expand_path("templates", __dir__)

      def create_migration_file
        migration_template "add_signature_to_acta_events.rb.tt",
                           File.join(db_migrate_path, "add_signature_to_acta_events.rb")
      end
    end
  end
end
