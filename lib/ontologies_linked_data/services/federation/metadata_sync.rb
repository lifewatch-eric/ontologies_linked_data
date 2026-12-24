require 'digest'
require 'date'
require 'securerandom'
require_relative 'source_resolver'
require_relative 'field_policy'
require_relative 'snapshot'
require_relative 'model_mapper'
require_relative 'remote_client'
require_relative 'redis_lock'
require_relative 'write_reservation'
require_relative 'recovery_journal'
require_relative 'correspondence'

module LinkedData
  module Services
    module Federation
      class MetadataSync
        PROVENANCE_FIELDS = %i[metadataSyncedAt metadataSyncSource metadataSyncError metadataSyncRevision metadataSyncApprovedSource].freeze
        class Failure < StandardError
          attr_reader :error_code
          def initialize(code)
            @error_code = code
            super(code.to_s)
          end
        end
        Result = Struct.new(:state, :source, :managed_fields, :last_synced_at, :error_code,
                            :changed_fields, :cleared_fields, :reprocessing_queued, keyword_init: true) do
          def success?
            error_code.nil? && state == :synced
          end

          # "field=value; ..." of local values the canonical portal emptied, for its curators (#850).
          def cleared_log
            Hash(cleared_fields).map do |field, value|
              shown = Array(value.is_a?(Hash) ? value.values.flatten : value).map { |v| v.respond_to?(:id) ? person(v) : v.to_s }
              "#{field}=#{shown.join(' | ')[0, 500]}"
            end.join('; ')
          end

          # Curators know people by name and e-mail, not by our local record address.
          def person(record)
            %i[name email].each { |f| record.bring(f) if record.respond_to?(:bring?) && record.bring?(f) }
            label = [record.name, ("<#{record.email}>" unless record.email.to_s.empty?)].compact.join(' ')
            label.strip.empty? ? record.id.to_s : label
          rescue StandardError
            record.id.to_s
          end
        end
        Candidate = Struct.new(:record, :pointer, :snapshot, :mapper, :before, :provenance,
                               :source_private, keyword_init: true)

        def initialize(source:, client:, lock:, queue: nil, clock: -> { DateTime.now.new_offset(0) }, portals: [])
          @source, @client, @lock, @queue, @clock = source, client, lock, queue, clock
          @portals = portals
        end

        def preview(submission:, actor:)
          raise Failure.new(:sync_disabled) unless Federation.enabled?
          target = fresh(submission)
          target.send(:write_permission_check, user: actor)
          raise Failure.new(:sync_in_progress) if reservation.state.owner
          raise Failure.new(:submission_correspondence_required) unless Correspondence.expected_uri(target, @source)
          candidate = prepare(submission: target, actor: actor, correspondence: :same_id)
          target.ontology.bring(:acronym) if target.ontology.bring?(:acronym)
          {state: :review, error_code: nil, review_token: review_store.issue(target, actor),
            local: {acronym: target.ontology.acronym, submission_id: target.submissionId,
              version: candidate.before[:version], released: candidate.before[:released]},
            source: {portal: @source.portal, acronym: @source.acronym, submission_id: candidate.snapshot.source_submission_id,
              ui_url: @source.ui_url, submission_url: @source.submission_url(candidate.snapshot.source_submission_id),
              version: candidate.snapshot.values[:version], released: candidate.snapshot.values[:released]}}
        rescue Failure, RemoteClient::Failure => error
          {state: :warning, error_code: error.error_code}
        ensure
          candidate.mapper.rollback! if candidate
        end

        def confirm(submission:, actor:, review_token:)
          return disabled unless Federation.enabled?
          @actor, @attempt = actor, nil
          target = fresh(submission)
          target.send(:write_permission_check, user: actor)
          @lock.synchronize('federation:metadata-sync:write') do
            raise Failure.new(:sync_in_progress) if reservation.state.owner
            raise Failure.new(:review_expired) unless review_store.consume(target, actor, review_token)
            revision = target.metadataSyncRevision
            target.metadataSyncApprovedSource = RDF::URI.new(Correspondence.expected_uri(target, @source))
            target.metadataSyncRevision = SecureRandom.uuid
            target.metadataSyncError = nil
            pointer = Struct.new(:pointer, :source_private).new(target.pullLocation.to_s, false)
            persist(target, expected_revision: revision, candidate: pointer)
            result(target).tap { |value| value.state = :confirmed }
          end
        rescue RedisLock::Busy
          result(target, error: :sync_in_progress)
        rescue Failure => error
          result(target, error: error.error_code)
        rescue ArgumentError
          result(target, error: :review_expired)
        rescue StandardError
          result(target || submission, error: :sync_unavailable)
        end

        def call(submission:, actor:, correspondence: nil)
          return disabled unless Federation.enabled?
          @actor, @attempt = actor, nil
          target = fresh(submission)
          target.send(:write_permission_check, user: actor)
          return result(target, error: @source.error_code || :source_unavailable) unless @source.consumer?
          return result(target, error: :sync_in_progress) if reservation.state.owner
          unless Correspondence.approved?(target, @source) && correspondence != :unverified
            return fail_result(target, :submission_correspondence_required)
          end
          correspondence = :same_id
          # Shared references require one writer; the RDF reservation survives an expired Redis lease.
          @lock.synchronize('federation:metadata-sync:write') do |lease|
            candidate, phase, reprocess = nil, :preparing, false
            begin
              state = reservation.state
              return result(target, error: :sync_in_progress) if state.owner
              candidate = prepare(submission: target, actor: actor, correspondence: correspondence)
              ensure_current!(candidate, lease)
              reprocess = FieldPolicy.requires_reprocessing?(candidate.snapshot.changed_fields)
              raise Failure.new(:processing_queue_unavailable) if reprocess && !@queue
              @attempt = SecureRandom.uuid
              phase = :reserving
              journal = RecoveryJournal.capture(target, candidate.mapper)
              raise Failure.new(:sync_in_progress) unless reservation.claim(state.epoch, @attempt, journal: journal)
              ensure_current!(candidate)
              candidate.mapper.save_pending!
              ensure_current!(candidate)
              assign(target, candidate.snapshot.values)
              target.metadataSyncSource = RDF::URI.new(@source.submission_url(candidate.snapshot.source_submission_id))
              target.metadataSyncError = nil
              target.metadataSyncRevision = @attempt
              phase = :publishing
              persist(target, expected_revision: candidate.provenance[:metadataSyncRevision],
                candidate: candidate, updates: candidate.mapper.updates, publish: true)
              @queue.call(target) if reprocess
              target.metadataSyncedAt = @clock.call
              phase = :finalizing
              persist(target, expected_revision: @attempt, candidate: candidate, complete: true, index: false)
              @attempt = nil
              result(target, fields: candidate.snapshot.changed_fields, queued: reprocess, cleared: candidate.snapshot.cleared)
            rescue StandardError => error
              code = error.is_a?(Failure) || error.is_a?(RemoteClient::Failure) ? error.error_code : :sync_failed
              if phase == :finalizing
                begin
                  # A lost finalization response must not undo a committed, released snapshot.
                  if reservation.state.owner != @attempt
                    @attempt = nil
                    return result(target, fields: candidate.snapshot.changed_fields, queued: reprocess,
                      cleared: candidate.snapshot.cleared)
                  end
                rescue StandardError
                  return result(target, error: :persistence_recovery_required,
                    last_synced_at: candidate.provenance[:metadataSyncedAt])
                end
              end
              recover(target, candidate, phase, code)
            end
          end
        rescue RedisLock::Busy
          result(target || submission, error: :sync_in_progress)
        rescue StandardError
          fail_result(target || submission, :sync_unavailable)
        end
        def prepare(submission:, actor:, correspondence: :unverified)
          pointer = submission.pullLocation.to_s
          unless correspondence == :same_id && source_matches?(pointer)
            raise Failure.new(:submission_correspondence_required)
          end
          visibility = @client.ontology
          source_visibility = visibility.is_a?(Hash) ? visibility['viewingRestriction'] : nil
          raise Failure.new(:invalid_source_metadata) unless %w[public private].include?(source_visibility)
          ontology = submission.ontology
          ontology.bring(:viewingRestriction) if ontology.bring?(:viewingRestriction)
          if source_visibility == 'private' && ontology.viewingRestriction != 'private'
            raise Failure.new(:source_visibility_conflict)
          end
          before = values(submission, FieldPolicy::SYNC_FIELDS)
          mapper = ModelMapper.new(source: @source, actor: actor, target: submission)
          begin
            response = @client.latest_submission
            raise Failure.new(:incomplete_source_metadata) unless response.is_a?(Hash) && response.key?('pullLocation')
            upstream = SourceResolver.resolve(pull_location: response['pullLocation'], portals: @portals,
              local_origin: [@source.api_base, @source.ui_base], acronym: @source.acronym)
            raise Failure.new(:source_not_canonical) if upstream.managed?
            snapshot = Snapshot.prepare(response: response, previous: before,
              mapper: ->(field, value) { with_local_catalog(field, mapper.call(field, value)) }, correspondence: correspondence)
            raise Failure.new(snapshot.error_code) unless snapshot.success?
            if source_visibility == 'private' && (mapper.pending_records.any? || mapper.updates.any?)
              raise Failure.new(:source_visibility_conflict)
            end
          rescue RemoteClient::Failure
            mapper.rollback!
            raise
          rescue Failure
            mapper.rollback!
            raise
          rescue StandardError
            mapper.rollback!
            raise Failure.new(:source_unavailable)
          end
          Candidate.new(record: submission, pointer: pointer, snapshot: snapshot, mapper: mapper,
                        before: before, provenance: values(submission, PROVENANCE_FIELDS),
                        source_private: source_visibility == 'private')
        end

        private

        # Reads nothing, so a disabled sync cannot reach the store or record an error.
        def disabled
          Result.new(state: :warning, error_code: :sync_disabled, managed_fields: [], changed_fields: [], cleared_fields: {})
        end

        def fresh(record)
          FieldPolicy.with_all_languages do
            LinkedData::Models::OntologySubmission.find(record.id)
              .include(LinkedData::Models::OntologySubmission.attributes).first ||
              raise(Failure.new(:local_submission_missing))
          end
        end

        # The ontology is available here too (#850, 23 Dec 2026). Added before the comparison, so repeat syncs see no change.
        # Not in ModelMapper: EditPolicy maps submitted forms with it and would reject unchanged ones.
        def with_local_catalog(field, value)
          field == :includedInDataCatalog ? value | [RDF::URI.new(LinkedData.settings.rest_url_prefix.to_s)] : value
        end

        def source_matches?(pointer)
          source = SourceResolver.resolve(pull_location: pointer,
            portals: [{name: @source.portal, api: @source.api_base, ui: @source.ui_base}],
            local_origin: [], acronym: @source.acronym)
          source.consumer? && source.acronym == @source.acronym
        end

        def ensure_current!(candidate, lease = nil)
          held = lease ? lease.held? : reservation.state.owner == @attempt
          raise Failure.new(:sync_lock_lost) unless held
          current = fresh(candidate.record)
          if current.metadataSyncRevision != candidate.provenance[:metadataSyncRevision]
            raise Failure.new(:local_metadata_changed)
          end
          unless current.pullLocation.to_s == candidate.pointer && current.submissionId == candidate.record.submissionId
            raise Failure.new(:source_changed)
          end
          unless FieldPolicy.changed_fields(candidate.before, values(current, FieldPolicy::SYNC_FIELDS)).empty?
            raise Failure.new(:local_metadata_changed)
          end
        end

        def values(record, fields)
          fields.to_h { |field| [field, FieldPolicy.read(record, field)] }
        end

        def assign(record, attributes)
          attributes.each { |field, value| record.public_send("#{field}=", value) }
        end

        def reservation
          @write_reservation ||= WriteReservation.new
        end

        def review_store
          settings = LinkedData.settings
          Correspondence.new(@source, Redis.new(host: settings.goo_redis_host, port: settings.goo_redis_port))
        end

        def recover(target, candidate, phase, code)
          stage = :persistence
          begin
            if @attempt
              state = reservation.state
              if state.owner == @attempt
                compensate(target, candidate) if state.published == @attempt
                stage = :references # rubocop:disable Lint/UselessAssignment -- Read by rescue if rollback raises.
                candidate.mapper.rollback! if candidate
                stage = :reservation
                raise Failure.new(:persistence_recovery_required) unless reservation.release(@attempt)
                @attempt = nil
              elsif phase == :reserving
                candidate.mapper.rollback! if candidate
                @attempt = nil
              else
                return result(target, error: :persistence_recovery_required,
                  last_synced_at: candidate && candidate.provenance[:metadataSyncedAt])
              end
            else
              stage = :references
              candidate.mapper.rollback! if candidate
            end
          rescue StandardError
            code = stage == :references ? :reference_cleanup_required : :persistence_recovery_required
          end
          return result(target, error: code) if code == :sync_in_progress
          known_time = candidate ? candidate.provenance[:metadataSyncedAt] : target.metadataSyncedAt
          fail_result(target, code, last_synced_at: known_time)
        end

        def compensate(target, candidate)
          current = fresh(target)
          previous_revision = current.metadataSyncRevision
          if previous_revision == @attempt
            assign(current, candidate.before.merge(candidate.provenance))
          end
          persist(current, expected_revision: previous_revision,
            updates: candidate.mapper.compensation_updates, undo: true)
        end

        # Records loaded with all languages hold language maps ({"@none" => [...]}) that Goo's
        # validators reject; persist writes those maps back as tagged literals, so only other errors block.
        def persistable?(item)
          return true if item.valid?
          item.errors.keys.all? { |field| item.instance_variable_get("@#{field}").is_a?(Hash) }
        end

        def persist(record, expected_revision: nil, candidate: nil, updates: [],
                    publish: false, undo: false, complete: false, index: true)
          fields = record.modified_attributes.to_a & (FieldPolicy::SYNC_FIELDS + PROVENANCE_FIELDS)
          record.send(:write_permission_check, user: @actor) unless fields.empty?
          raise Failure.new(:invalid_source_metadata) unless persistable?(record)
          subject, graph = record.id.to_ntriples, record.graph.to_ntriples
          revision = record.class.attribute_uri(:metadataSyncRevision).to_ntriples
          previous = RDF::Literal.new(expected_revision.to_s).to_ntriples
          condition = expected_revision.nil? ? "NOT EXISTS { GRAPH #{graph} { #{subject} #{revision} ?revision } }" :
            "EXISTS { GRAPH #{graph} { #{subject} #{revision} #{previous} } }"
          guards = ["FILTER (#{condition})", @attempt ? reservation.guard(@attempt) : reservation.guard_clear]
          guards << "FILTER EXISTS { #{reservation.publication(@attempt)} }" if complete
          if candidate
            pointer = record.class.attribute_uri(:pullLocation).to_ntriples
            guards << "FILTER EXISTS { GRAPH #{graph} { #{subject} #{pointer} #{RDF::URI.new(candidate.pointer).to_ntriples} } }"
            if candidate.source_private
              ontology = record.ontology
              predicate = ontology.class.attribute_uri(:viewingRestriction).to_ntriples
              guards << "FILTER EXISTS { GRAPH #{ontology.graph.to_ntriples} { #{ontology.id.to_ntriples} #{predicate} \"private\" } }"
            end
          end
          operations = fields.empty? ? [] : [{record: record, values: values(record, fields)}]
          operations += updates
          deletes, inserts, selections = [], [], []
          operations.each_with_index do |operation, position|
            item, attributes = operation.values_at(:record, :values)
            attributes.each { |field, value| item.public_send("#{field}=", value) }
            raise Failure.new(:invalid_source_metadata) unless persistable?(item)
            id, named_graph = item.id.to_ntriples, item.graph.to_ntriples
            predicates = attributes.keys.map { |field| item.class.attribute_uri(field, item.collection).to_ntriples }
            deletes << "GRAPH #{named_graph} { #{id} ?p#{position} ?old#{position} }"
            selections << "{ VALUES ?p#{position} { #{predicates.join(' ')} } OPTIONAL { GRAPH #{named_graph} { #{id} ?p#{position} ?old#{position} } } }"
            triples = attributes.zip(predicates).flat_map do |(_field, value), predicate|
              objects = value.is_a?(Hash) ? language_literals(value) : Array(value)
              objects.map do |object|
                object = object.id if object.respond_to?(:id)
                object = RDF::Literal.new(object) unless object.respond_to?(:to_ntriples)
                "#{id} #{predicate} #{object.to_ntriples} ."
              end
            end.join("\n")
            inserts << "GRAPH #{named_graph} { #{triples} }"
          end
          selections << "{ VALUES ?entry { #{subject} } }" if selections.empty?
          inserts << reservation.publication(@attempt) if publish
          deletes << reservation.publication(@attempt) if undo
          deletes << reservation.completion(@attempt) if complete
          Federation.sparql_update("DELETE { #{deletes.join(' ')} } INSERT { #{inserts.join(' ')} } " \
            "WHERE { { #{selections.join(' UNION ')} } #{guards.join(' ')} }")
          state = reservation.state
          valid_receipt = if complete
                            state.owner != @attempt
                          elsif publish
                            state.owner == @attempt && state.published == @attempt
                          elsif undo
                            state.owner == @attempt && state.published.nil?
                          else
                            @attempt ? state.owner == @attempt : state.owner.nil?
                          end
          stored = fresh(record)
          unless valid_receipt && FieldPolicy.same_value?(values(stored, fields), values(record, fields))
            if candidate&.source_private && stored.ontology.bring(:viewingRestriction).viewingRestriction != 'private'
              raise Failure.new(:source_visibility_conflict)
            end
            raise Failure.new(candidate && stored.pullLocation.to_s != candidate.pointer ? :source_changed : :local_metadata_changed)
          end
          if index
            operations.each do |operation|
              item = operation[:record]
              item.modified_attributes.clear
              item.ontology.bring_remaining if item.is_a?(LinkedData::Models::OntologySubmission)
              item.index
              if LinkedData.settings.enable_http_cache
                item.cache_invalidate
                item.cache_write
              end
            end
          end
        end

        def language_literals(values)
          values.flat_map do |language, texts|
            Array(texts).map { |text| RDF::Literal.new(text, language: language.to_s == '@none' ? nil : language.to_s) }
          end
        end

        def fail_result(record, code, last_synced_at: record.metadataSyncedAt)
          # Reload before saving the bounded error so concurrent local edits are not overwritten.
          begin
            current = fresh(record)
            owner = reservation.state.owner
            return result(current, error: code) if owner && owner != @attempt
            current.metadataSyncError = code.to_s
            # Retain known ownership on first-sync failures without claiming a successful sync.
            if current.metadataSyncedAt.nil? && current.metadataSyncSource.to_s.empty? &&
                @source.consumer? && source_matches?(current.pullLocation.to_s)
              current.metadataSyncSource = RDF::URI.new(@source.ontology_url)
            end
            persist(current, expected_revision: current.metadataSyncRevision)
            result(current, error: code)
          rescue StandardError
            result(record, error: code, last_synced_at: last_synced_at)
          end
        end

        def result(record, error: nil, fields: [], queued: false, cleared: {}, last_synced_at: record.metadataSyncedAt)
          Result.new(state: error ? :warning : :synced, error_code: error, cleared_fields: cleared,
            source: {portal: @source.portal, acronym: @source.acronym,
                     submission_id: record.submissionId, ui_url: @source.ui_url},
            managed_fields: FieldPolicy::SYNC_FIELDS, changed_fields: fields,
            last_synced_at: last_synced_at, reprocessing_queued: queued)
        end
      end
    end
  end
end
