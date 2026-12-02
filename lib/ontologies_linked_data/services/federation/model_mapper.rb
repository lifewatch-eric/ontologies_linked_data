require 'date'
require 'digest'
require 'uri'
require_relative 'field_policy'

module LinkedData
  module Services
    module Federation
      class ModelMapper
        # Addresses each portal generates for itself (#850, 2 Dec 2026): never copy the source's, use our own.
        GENERATED = {openSearchDescription: :open_search_default, uriLookupEndpoint: :uri_lookup_default,
                     endpoint: :default_sparql_endpoint}.freeze

        def initialize(source:, actor: nil, target: nil)
          @source = source
          @actor = actor
          @target = target
          @pending = {}
          @created = []
          @updates = {}
        end

        def call(field, value)
          field = FieldPolicy.canonical_field(field)
          raise ArgumentError, 'Local field cannot be synchronized' unless FieldPolicy.managed?(field)
          settings = LinkedData::Models::OntologySubmission.attribute_settings(field)
          rules = settings.fetch(:enforce, [])
          list = rules.include?(:list)
          return generated(field, value, list) if GENERATED.key?(field)
          return domains(value) if field == :hasDomain
          typed = (rules & %i[uri date_time boolean integer]).any?
          # lang=ALL responses wrap untagged typed values as {"@none" => value}.
          value = value.values.first if typed && value.is_a?(Hash) && value.keys.map(&:to_s) == ['@none']
          if value.is_a?(Hash) && !LinkedData::Models::OntologySubmission.range(field)
            raise ArgumentError, 'Unexpected multilingual typed value' if typed
            unless value.all? { |key, text| (key.to_s == '@none' || key.to_s.match?(/\A[a-zA-Z]{2,8}(?:-[a-zA-Z0-9]{1,8})*\z/)) && (list ? text.is_a?(Array) && text.all? { |v| v.is_a?(String) } : text.is_a?(String)) }
              raise ArgumentError, 'Invalid multilingual metadata'
            end
            return value.values.first if value.keys.map(&:to_s) == ['@none']
            return value.dup
          end
          return list ? [] : nil if value.nil? || (value.is_a?(String) && value.empty?)
          raise ArgumentError, 'Expected a metadata list' if list && !value.is_a?(Array)
          raise ArgumentError, 'Unexpected metadata list' if !list && value.is_a?(Array)
          if list
            value.map { |item| scalar(field, item, rules) }
          else
            scalar(field, value, rules)
          end
        rescue Date::Error
          raise ArgumentError, 'Invalid metadata date'
        end

        def pending_records
          @pending.values
        end

        def updates
          @updates.values.map { |update| {record: update[:record], values: update[:after]} }
        end

        def compensation_updates
          @updates.values.map { |update| {record: update[:record], values: update[:before]} }
        end

        def inspect
          "#<#{self.class.name}>"
        end

        def save_pending!
          pending_records.each do |record|
            next if @updates.key?(record.id.to_s)
            # Goo validates dependent references against stored records; stage children first.
            raise ArgumentError, 'Invalid source reference' unless record.valid?
            @created << record unless record.persistent?
            record.save(user: @actor)
          end
          @updates.each_value { |update| raise ArgumentError, 'Invalid source reference' unless update[:record].valid? }
        end

        def rollback!
          @created.reverse_each do |record|
            iri = record.id.to_ntriples
            used = Goo.sparql_query_client.query("ASK { GRAPH ?g { ?s ?p #{iri} FILTER(?s != #{iri}) } }")
            record.delete(user: @actor) if used == false && record.exist?
          end
          @created.clear
          @pending.clear
          @updates.clear
        end

        private

        def reference(range, value)
          raise ArgumentError, 'Incomplete source reference' unless value.is_a?(Hash)
          data = source_data(value)
          return contact(data) if range == LinkedData::Models::Contact
          return agent(data) if range == LinkedData::Models::Agent
          raise ArgumentError, 'Unsupported source reference'
        end

        def contact(data)
          name, email = data.values_at('name', 'email')
          unless [name, email].all? { |v| v.is_a?(String) && !v.strip.empty? }
            raise ArgumentError, 'Incomplete source contact'
          end
          existing = LinkedData::Models::Contact.where(name: name, email: email).include(:name, :email).first
          return existing if existing
          stage(LinkedData::Models::Contact, ['contact', name, email].join("\0"), name: name, email: email)
        end

        def agent(data, ancestors = [])
          data = source_data(data)
          source_id = data['@id'] || data['id']
          uri = URI.parse(source_id.to_s)
          unless %w[http https].include?(uri.scheme) && uri.host && !uri.userinfo && !uri.query && !uri.fragment
            raise ArgumentError, 'Missing stable source agent identity'
          end
          raise ArgumentError, 'Circular source agent affiliation' if ancestors.include?(source_id) || ancestors.size >= 8
          id = local_id(LinkedData::Models::Agent, source_id)
          return @pending[id.to_s] if @pending.key?(id.to_s)
          existing = LinkedData::Models::Agent.find(id).include(LinkedData::Models::Agent.attributes).first
          unless @actor && @actor.respond_to?(:persistent?) && @actor.persistent?
            raise ArgumentError, 'Local creator required for imported agents'
          end
          unless data['name'].is_a?(String) && !data['name'].strip.empty? && %w[person organization].include?(data['agentType'])
            raise ArgumentError, 'Incomplete source agent'
          end
          previous_pending = @pending.keys
          identifiers = if existing && !data.key?('identifiers')
                          existing.identifiers
                        else
                          Array(data['identifiers']).map { |value| agent_identifier(value) }
                        end
          matches = existing ? [] : identifiers.flat_map do |identifier|
            LinkedData::Models::Agent.where(identifiers: identifier).include(LinkedData::Models::Agent.attributes).to_a
          end.uniq { |record| record.id.to_s }
          if matches.empty? && !existing && data['email'].is_a?(String) && !data['email'].strip.empty?
            # E-mail is unique locally: an agent that already exists here is reused unchanged.
            matches = LinkedData::Models::Agent.where(email: data['email']).include(LinkedData::Models::Agent.attributes).to_a
          end
          raise ArgumentError, 'Ambiguous source agent identifiers' if matches.size > 1
          if matches.size == 1
            (@pending.keys - previous_pending).each { |key| @pending.delete(key) }
            return matches.first
          end
          attrs = data.select { |key, _| %w[name agentType homepage acronym email].include?(key) }.transform_keys(&:to_sym)
          attrs[:identifiers] = identifiers
          attrs[:affiliations] = if existing && !data.key?('affiliations')
                                   existing.affiliations
                                 else
                                   Array(data['affiliations']).map do |value|
                                     raise ArgumentError, 'Incomplete source affiliation' unless value.is_a?(Hash)
                                     agent(value.transform_keys(&:to_s), ancestors + [source_id])
                                   end
                                 end
          if existing
            before = attrs.keys.to_h { |field| [field, FieldPolicy.read(existing, field)] }
            unless FieldPolicy.same_value?(before, attrs)
              attrs.each { |field, value| existing.public_send("#{field}=", value) }
              @updates[id.to_s] = {record: existing, before: before, after: attrs}
              @pending[id.to_s] = existing
            end
            existing
          else
            attrs[:creator] = @actor
            stage(LinkedData::Models::Agent, source_id, attrs)
          end
        rescue URI::InvalidURIError
          raise ArgumentError, 'Invalid source agent identity'
        end

        def agent_identifier(value)
          raise ArgumentError, 'Incomplete source identifier' unless value.is_a?(Hash)
          data = source_data(value)
          agency, notation = data.values_at('schemaAgency', 'notation')
          klass = LinkedData::Models::AgentIdentifier
          unless klass::IDENTIFIER_SCHEMES.key?(agency.to_s.to_sym) && notation.is_a?(String) && !notation.empty?
            raise ArgumentError, 'Unsupported source identifier'
          end
          id = klass.generate_identifier(notation, agency)
          existing = klass.find(id).include(klass.attributes).first
          return existing if existing
          return @pending[id.to_s] if @pending.key?(id.to_s)
          record = klass.new(notation: notation, schemaAgency: agency, creator: @actor)
          @pending[id.to_s] = record
        end

        def stage(klass, identity, attrs)
          id = local_id(klass, identity)
          @pending[id.to_s] ||= begin
            record = klass.new(attrs)
            record.id = id
            record
          end
        end

        def generated(field, value, list)
          blank = value.nil? || value == [] || (value.is_a?(String) && value.strip.empty?) ||
                  (value.is_a?(Hash) && value.values.all? { |v| v.nil? || v == [] || v.to_s.strip.empty? })
          return list ? [] : nil if blank
          raise ArgumentError, 'Local submission required' unless @target
          @target.ontology.bring(:acronym) if @target.ontology.bring?(:acronym)
          LinkedData::Models::OntologySubmission.public_send(GENERATED[field], @target)
        end

        # Category addresses are portal-specific; keep one only when a local category has the same acronym.
        def domains(value)
          value = value.values.flatten if value.is_a?(Hash)
          Array(value).flat_map { |item| item.to_s.include?('/categories/') ? item.to_s.split(/,\s*/) : [item.to_s] }.map(&:strip).reject(&:empty?).filter_map do |item|
            acronym = item[%r{/categories/([A-Za-z0-9_.-]+)/?\z}, 1]
            next item unless acronym
            category = LinkedData::Models::Category.find(acronym).first
            category&.id&.to_s
          end.uniq
        end

        # Agent and contact fields are plain text here; lang=ALL may tag them ({"en" => "Name"}, BiodivPortal ETS).
        def source_data(data)
          data.transform_keys(&:to_s).transform_values do |value|
            next value unless value.is_a?(Hash) && !value.empty? &&
                              value.all? { |key, text| key.to_s.match?(/\A(?:@none|[a-z]{2,3}(?:-[A-Za-z0-9]{1,8})*)\z/) && (text.nil? || text.is_a?(String)) }
            texts = value.transform_keys(&:to_s)
            texts['@none'] || texts['en'] || texts.values.compact.first
          end
        end

        def local_id(klass, identity)
          digest = Digest::SHA256.hexdigest(@source.api_base + "\0" + identity)
          RDF::URI.new(klass.id_prefix + 'federated-' + digest)
        end

        def scalar(field, value, rules)
          range = LinkedData::Models::OntologySubmission.range(field)
          return reference(range, value) if range
          if rules.include?(:uri)
            uri = RDF::URI.new(value.to_s)
            raise ArgumentError, 'Invalid metadata IRI' unless uri.valid? && uri.absolute?
            uri
          elsif rules.include?(:date_time)
            DateTime.iso8601(value.to_s).new_offset(0)
          elsif rules.include?(:boolean)
            raise ArgumentError, 'Expected boolean metadata' unless value == true || value == false
            value
          elsif value.is_a?(Hash)
            unless value.all? { |key, text| key.to_s.match?(/\A[a-zA-Z]{2,8}(?:-[a-zA-Z0-9]{1,8})*\z/) && text.is_a?(String) }
              raise ArgumentError, 'Invalid multilingual metadata'
            end
            value.dup
          else
            raise ArgumentError, 'Invalid scalar metadata' unless value.is_a?(String) || value.is_a?(Numeric)
            value
          end
        end
      end
    end
  end
end
