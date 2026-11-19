require_relative 'field_policy'
require_relative 'write_reservation'
require_relative 'redis_lock'

module LinkedData
  module Services
    module Federation
      class RecoveryJournal
        class Conflict < StandardError
          def initialize
            super('recovery_requires_review')
          end
        end
        MODELS = %w[OntologySubmission Agent Contact AgentIdentifier].freeze

        def self.capture(target, mapper)
          root = entry(target, FieldPolicy::SYNC_FIELDS + MetadataSync::PROVENANCE_FIELDS)
          updates = mapper.updates.map do |update|
            item = entry(update[:record], update[:values].keys)
            item['after'] = triples(update[:record], update[:values])
            item
          end
          created = mapper.pending_records.reject(&:persistent?).map { |record| entry(record, []) }
          {'target' => target.id.to_s, 'records' => [root] + updates, 'created' => created}
        end

        def self.entry(record, fields)
          item = {'model' => record.class.name.split('::').last, 'id' => record.id.to_s,
            'graph' => record.graph.to_ntriples,
            'predicates' => fields.map { |field| record.class.attribute_uri(field, record.collection).to_ntriples }}
          item['before'] = stored_triples(item)
          item
        end

        def self.stored_triples(item)
          return [] if item['predicates'].empty?
          subject = RDF::URI.new(item.fetch('id')).to_ntriples
          query = "SELECT ?p ?o WHERE { VALUES ?p { #{item.fetch('predicates').join(' ')} } GRAPH #{item.fetch('graph')} { #{subject} ?p ?o } }"
          Goo.sparql_query_client.query(query).map { |row| "#{subject} #{row[:p].to_ntriples} #{row[:o].to_ntriples} ." }.sort
        end

        def self.triples(record, attributes)
          attributes.flat_map do |field, value|
            predicate = record.class.attribute_uri(field, record.collection).to_ntriples
            objects = if value.is_a?(Hash)
                        value.flat_map { |language, texts| Array(texts).map { |text| RDF::Literal.new(text, language: language.to_s == '@none' ? nil : language.to_s) } }
                      else
                        Array(value)
                      end
            objects.map do |object|
              object = object.id if object.respond_to?(:id)
              object = RDF::Literal.new(object) unless object.respond_to?(:to_ntriples)
              "#{record.id.to_ntriples} #{predicate} #{object.to_ntriples} ."
            end
          end.sort
        end

        def self.recover(token:, actor:, worker_stopped: false)
          raise ArgumentError, 'Confirm all metadata writers and other recovery processes have stopped' unless worker_stopped == true
          raise ArgumentError, 'Administrator required' unless actor&.admin?
          raise ArgumentError, 'Invalid reservation token' unless token.to_s.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/)
          settings = LinkedData.settings
          redis = Redis.new(host: settings.goo_redis_host, port: settings.goo_redis_port)
          RedisLock.new(redis: redis).synchronize('federation:metadata-sync:write') do
            new(token, actor).recover
          end
        end

        def initialize(token, actor)
          @token, @actor, @reservation = token, actor, WriteReservation.new
        end

        def inspect
          "#<#{self.class.name}>"
        end

        def recover
          raise Conflict unless @reservation.state.owner == @token
          journal = @reservation.journal(@token)
          raise Conflict unless journal.is_a?(Hash) && journal['records'].is_a?(Array) && journal['created'].is_a?(Array)
          root = journal['records'].first
          raise Conflict unless root && root['id'] == journal['target'] && root['model'] == 'OntologySubmission'
          target = find(root)
          raise Conflict unless target
          target.send(:write_permission_check, user: @actor)
          restore(journal['records'], target) if @reservation.state.published == @token
          raise Conflict unless @reservation.state.owner == @token && @reservation.state.published.nil?
          journal['records'].each { |item| refresh(find(item)) }
          journal['created'].reverse_each do |item|
            record = find(item)
            iri = RDF::URI.new(item.fetch('id')).to_ntriples
            used = Goo.sparql_query_client.query("ASK { GRAPH ?g { ?s ?p #{iri} FILTER(?s != #{iri}) } }")
            if used != false
              raise Conflict unless record
              next
            end
            if record
              record.delete(user: @actor)
            else
              record = LinkedData::Models.const_get(item.fetch('model')).new
              record.id = RDF::URI.new(item.fetch('id'))
            end
            # A previous recovery may have died after RDF deletion but before external cleanup.
            record.unindex if record.class.index_enabled?
            record.cache_invalidate if LinkedData.settings.enable_http_cache
          end
          raise Conflict unless @reservation.release(@token)
          :recovered
        end

        private

        def find(item)
          raise Conflict unless MODELS.include?(item['model'])
          model = LinkedData::Models.const_get(item['model'])
          load_record = -> { model.find(RDF::URI.new(item.fetch('id'))).include(model.attributes).first }
          item['model'] == 'OntologySubmission' ? FieldPolicy.with_all_languages(&load_record) : load_record.call
        end

        def restore(records, target)
          raise Conflict unless target.metadataSyncRevision == @token
          deletes, inserts, selections, guards = [], [], [], []
          records.each_with_index do |item, index|
            expected = self.class.stored_triples(item)
            raise Conflict if index.positive? && expected != item['after'] && expected != item['before']
            id, graph = RDF::URI.new(item.fetch('id')).to_ntriples, item.fetch('graph')
            predicates = item.fetch('predicates').join(' ')
            deletes << "GRAPH #{graph} { #{id} ?p#{index} ?old#{index} }"
            inserts << "GRAPH #{graph} { #{item.fetch('before').join(' ')} }"
            selections << "{ VALUES ?p#{index} { #{predicates} } OPTIONAL { GRAPH #{graph} { #{id} ?p#{index} ?old#{index} } } }"
            # Compare the entire affected predicate set inside the update, including absent values.
            expected.each { |triple| guards << "FILTER EXISTS { GRAPH #{graph} { #{triple} } }" }
            # Exact predicate/object matching uses RDF terms directly, preserving language and datatype.
            pairs = expected.map { |triple| triple.delete_prefix(id + ' ').sub(/ \.\z/, '') }.map { |pair| "(#{pair})" }.join(' ')
            guards << "FILTER NOT EXISTS { GRAPH #{graph} { #{id} ?actualP ?actualO FILTER(?actualP IN (#{item['predicates'].join(',')})) } FILTER NOT EXISTS { VALUES (?allowedP ?allowedO) { #{pairs} } FILTER(?actualP = ?allowedP && ?actualO = ?allowedO) } }"
          end
          deletes << @reservation.publication(@token)
          revision = target.class.attribute_uri(:metadataSyncRevision).to_ntriples
          guards << @reservation.guard(@token)
          guards << "FILTER EXISTS { #{@reservation.publication(@token)} }"
          guards << "FILTER EXISTS { GRAPH #{target.graph.to_ntriples} { #{target.id.to_ntriples} #{revision} #{RDF::Literal.new(@token).to_ntriples} } }"
          Goo.sparql_update_client.update("DELETE { #{deletes.join(' ')} } INSERT { #{inserts.join(' ')} } WHERE { { #{selections.join(' UNION ')} } #{guards.join(' ')} }")
          raise Conflict unless @reservation.state.owner == @token && @reservation.state.published.nil?
        end

        def refresh(record)
          raise Conflict unless record
          record.index
          if LinkedData.settings.enable_http_cache
            record.cache_invalidate
            record.cache_write
          end
        end
      end
    end
  end
end
