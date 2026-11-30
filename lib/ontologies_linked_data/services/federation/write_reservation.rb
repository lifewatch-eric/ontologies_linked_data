require 'json'
require 'digest'

module LinkedData
  module Services
    module Federation
      # sparql-client's Redis query cache only accepts single-graph update objects, so raw
      # multi-graph updates bypass it and then invalidate every graph they name.
      def self.sparql_update(query)
        client = Goo.sparql_update_client
        update = query.dup
        update.define_singleton_method(:options) { {bypass_cache: true} }
        client.update(update)
        cache = client.respond_to?(:cache) ? client.cache : nil
        query.scan(/GRAPH <([^>]+)>/).flatten.uniq.each { |graph| cache.invalidate(graph) } if cache&.redis_cache
      end

      class WriteReservation
        class Unavailable < StandardError; end
        State = Struct.new(:epoch, :owner, :published, keyword_init: true)
        attr_reader :graph

        def initialize
          model = LinkedData::Models::OntologySubmission
          base = model.attribute_uri(:metadataSyncRevision).to_s
          @graph = model.uri_type.to_ntriples
          @subject = RDF::URI.new(model.uri_type.to_s + '/federation_metadata_sync/write').to_ntriples
          @predicates = {epoch: RDF::URI.new(base), owner: RDF::URI.new(base + '/pending'),
            published: RDF::URI.new(base + '/published')}.transform_values(&:to_ntriples)
          @journal_graph = RDF::URI.new(model.uri_type.to_s + '/federation_metadata_sync/recovery').to_ntriples
          @journal_predicate = RDF::URI.new(base + '/snapshot').to_ntriples
        end

        def state
          result = State.new
          query = "SELECT ?field ?value WHERE { VALUES ?field { #{@predicates.values.join(' ')} } " \
            "GRAPH #{@graph} { #{@subject} ?field ?value } }"
          Goo.sparql_query_client.query(query).each_solution do |row|
            name = @predicates.key(row[:field].to_ntriples)
            raise Unavailable, 'sync_unavailable' if result.public_send(name)
            result.public_send("#{name}=", row[:value].to_s)
          end
          if (result.owner && !result.epoch) || (result.published && result.published != result.owner)
            raise Unavailable, 'sync_unavailable'
          end
          result
        end

        def claim(expected_epoch, token, journal: nil)
          previous = literal(expected_epoch)
          condition = expected_epoch.nil? ?
            "NOT EXISTS { GRAPH #{@graph} { #{@subject} #{@predicates[:epoch]} ?epoch } }" :
            "EXISTS { GRAPH #{@graph} { #{@subject} #{@predicates[:epoch]} #{previous} } }"
          delete = expected_epoch.nil? ? '' : "GRAPH #{@graph} { #{@subject} #{@predicates[:epoch]} #{previous} }"
          insert = "GRAPH #{@graph} { #{@subject} #{@predicates[:epoch]} #{literal(token)} . " \
            "#{@subject} #{@predicates[:owner]} #{literal(token)} }"
          insert += " GRAPH #{@journal_graph} { #{journal_subject(token)} #{@journal_predicate} #{literal(JSON.generate(journal))} }" if journal
          Federation.sparql_update("DELETE { #{delete} } INSERT { #{insert} } WHERE { " \
            "VALUES ?entry { #{@subject} } FILTER (#{condition}) " \
            "FILTER NOT EXISTS { GRAPH #{@graph} { #{@subject} #{@predicates[:owner]} ?pending } } }")
          state.owner == token
        end

        def guard(token)
          "FILTER EXISTS { GRAPH #{@graph} { #{@subject} #{@predicates[:owner]} #{literal(token)} } }"
        end

        def guard_clear
          "FILTER NOT EXISTS { GRAPH #{@graph} { #{@subject} #{@predicates[:owner]} ?pending } }"
        end

        def publication(token)
          "GRAPH #{@graph} { #{@subject} #{@predicates[:published]} #{literal(token)} }"
        end

        def completion(token)
          triples = "GRAPH #{@graph} { #{@subject} #{@predicates[:owner]} #{literal(token)} . " \
            "#{@subject} #{@predicates[:published]} #{literal(token)} }"
          data = journal_literal(token)
          triples += " GRAPH #{@journal_graph} { #{journal_subject(token)} #{@journal_predicate} #{data.to_ntriples} }" if data
          triples
        end

        def journal(token)
          data = journal_literal(token)
          data && JSON.parse(data.to_s)
        end

        def release(token)
          Federation.sparql_update("DELETE { #{completion(token)} } WHERE { " \
            "VALUES ?entry { #{@subject} } #{guard(token)} }")
          state.owner != token
        end

        private

        def journal_subject(token)
          RDF::URI.new(LinkedData::Models::OntologySubmission.uri_type.to_s + '/federation_metadata_sync/recovery/' + Digest::SHA256.hexdigest(token)).to_ntriples
        end

        def journal_literal(token)
          rows = Goo.sparql_query_client.query("SELECT ?data WHERE { GRAPH #{@journal_graph} { #{journal_subject(token)} #{@journal_predicate} ?data } }").to_a
          raise Unavailable, 'sync_unavailable' if rows.size > 1
          rows.first && rows.first[:data]
        end

        def literal(value)
          RDF::Literal.new(value.to_s).to_ntriples
        end
      end
    end
  end
end
