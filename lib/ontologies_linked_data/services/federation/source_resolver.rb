require 'uri'

module LinkedData
  module Services
    module Federation
      class SourceResolver
        IDENTIFIER = /\A[A-Za-z0-9_.-]+\z/
        POSITIVE_ID = /\A[1-9][0-9]*\z/

        Source = Struct.new(:state, :portal, :api_base, :ui_base, :acronym,
                            :submission_id, :error_code, keyword_init: true) do
          def consumer?
            state == :consumer
          end

          def managed?
            consumer? || state == :unavailable
          end

          def submission_url(id)
            raise ArgumentError, 'Invalid submission ID' unless POSITIVE_ID.match?(id.to_s)
            raise ArgumentError, 'Source unavailable' unless consumer?
            "#{api_base}/ontologies/#{acronym}/submissions/#{id.to_i}"
          end

          def ontology_url
            raise ArgumentError, 'Source unavailable' unless consumer?
            "#{api_base}/ontologies/#{acronym}"
          end

          def ui_url
            "#{ui_base}/ontologies/#{acronym}" if ui_base && acronym
          end
        end

        def self.resolve(pull_location:, portals:, local_origin:, acronym: nil)
          uri = parse(pull_location)
          return Source.new(state: :local, error_code: :invalid_source) unless uri
          if Array(local_origin).filter_map { |value| parse(value) }.any? { |local| origin(local) == origin(uri) }
            return Source.new(state: :local)
          end

          entries = portals.is_a?(Hash) ? portals.values : Array(portals)
          matches = entries.filter_map do |entry|
            next unless entry.is_a?(Hash)
            config = entry.transform_keys(&:to_sym)
            bases = [:api, :ui].filter_map { |key| parse(config[key]) }
            base = bases.find { |candidate| matches_base?(uri, candidate) }
            [config, base] if base
          end
          return Source.new(state: :disabled) if matches.empty?
          return Source.new(state: :unavailable, error_code: :ambiguous_source) unless matches.size == 1

          config, matched_base = matches.first
          api = parse(config[:api])
          ui = parse(config[:ui])
          source = Source.new(state: :unavailable, portal: config[:name],
                              error_code: :invalid_source_configuration)
          return source unless api && api.scheme == 'https' && !api.query && !api.fragment
          return source if ui && (ui.query || ui.fragment)
          source.api_base = base_url(api)
          source.ui_base = base_url(ui) if ui

          suffix = uri.path.delete_prefix(matched_base.path.sub(%r{/$}, ''))
          if suffix.empty? || suffix == '/'
            source.acronym = acronym.to_s if valid_identifier?(acronym.to_s)
          else
            match = %r{\A/ontologies/([A-Za-z0-9_.-]+)(?:/submissions/([1-9][0-9]*))?(?:/download)?/?\z}.match(suffix)
            return source.tap { |s| s.error_code = :invalid_source_path } unless match
            source.acronym = match[1] if valid_identifier?(match[1])
            source.submission_id = match[2].to_i if match[2]
          end
          return source.tap { |s| s.error_code = :ambiguous_source_resource } unless source.acronym
          source.state = :consumer
          source.error_code = nil
          source.freeze
        end

        def self.parse(value)
          uri = URI.parse(value.to_s)
          return unless %w[http https].include?(uri.scheme) && uri.host && !uri.userinfo
          uri
        rescue URI::InvalidURIError
          nil
        end
        private_class_method :parse

        # Pointers only identify a portal; requests always use the configured HTTPS base.
        # So an http:// pointer on a default port matches its https:// portal.
        def self.origin(uri)
          [uri.host.downcase, uri.port == uri.default_port ? :default : uri.port]
        end
        private_class_method :origin

        def self.matches_base?(uri, base)
          return false unless origin(uri) == origin(base)
          path = base.path.sub(%r{/$}, '')
          path.empty? || uri.path == path || uri.path.start_with?(path + '/')
        end
        private_class_method :matches_base?

        def self.base_url(uri)
          uri.to_s.sub(%r{/$}, '')
        end
        private_class_method :base_url

        def self.valid_identifier?(value)
          IDENTIFIER.match?(value) && value != '.' && value != '..'
        end
        private_class_method :valid_identifier?
      end
    end
  end
end
