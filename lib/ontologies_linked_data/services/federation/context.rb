require 'json'
require 'strscan'
require_relative 'metadata_sync'

module LinkedData
  module Services
    module Federation
      class Context
        SAFE_ERRORS = %i[
          submission_correspondence_required incomplete_source_metadata invalid_source_metadata
          missing_source_credential invalid_source_configuration invalid_source_path ambiguous_source
          ambiguous_source_resource source_visibility_conflict source_redirect_refused source_unauthorized
          source_submission_missing source_unavailable source_response_too_large processing_queue_unavailable
          sync_in_progress sync_lock_lost source_changed local_metadata_changed persistence_recovery_required
          reference_cleanup_required sync_unavailable sync_disabled sync_failed local_submission_missing source_not_canonical review_expired
        ].freeze
        attr_reader :source

        def initialize(submission, portals: nil, local_origins: nil)
          @submission = submission
          submission.bring_remaining if submission.respond_to?(:bring_remaining) && submission.persistent?
          ontology = submission.ontology
          ontology.bring(:acronym) if ontology.respond_to?(:bring?) && ontology.bring?(:acronym)
          @portals = self.class.normalize_portals(portals.nil? ? catalog_portals : portals)
          @source = SourceResolver.resolve(pull_location: submission.pullLocation, portals: @portals,
            local_origin: local_origins || own_origins, acronym: ontology.acronym)
          entry = @portals.find { |p| p[:api].to_s.sub(%r{/$}, '') == @source.api_base }
          @credential = entry && entry[:apikey]
        end

        def inspect
          "#<#{self.class.name}>"
        end
        alias to_s inspect

        def managed?
          @source.managed? || !@submission.metadataSyncSource.to_s.empty? || !@submission.metadataSyncApprovedSource.to_s.empty?
        end

        def correspondence
          Correspondence.approved?(@submission, @source) ? :same_id : :unverified
        end

        def status
          code = @source.error_code if @source.state == :unavailable
          code ||= :source_unavailable if managed? && !@source.consumer?
          if @source.consumer?
            if @submission.respond_to?(:persistent?) && @submission.persistent?
              begin
                code ||= :sync_in_progress if WriteReservation.new.state.owner
              rescue StandardError
                code ||= :sync_unavailable
              end
            end
            code ||= :missing_source_credential if @credential.to_s.empty?
            code ||= :submission_correspondence_required if correspondence != :same_id
            stored = @submission.metadataSyncError
            if !code && stored && !stored.to_s.empty?
              code = SAFE_ERRORS.find { |value| value.to_s == stored.to_s } || :sync_failed
            end
          end
          {
            state: code ? :warning : (@source.consumer? ? (@submission.metadataSyncedAt ? :synced : :ready) : @source.state),
            source: @source.consumer? ? {portal: @source.portal, acronym: @source.acronym,
              submission_id: @submission.submissionId, ui_url: @source.ui_url} : nil,
            managed_fields: managed? ? FieldPolicy::SYNC_FIELDS : [],
            last_synced_at: @submission.metadataSyncedAt,
            correspondence_confirmed: correspondence == :same_id,
            error_code: code
          }
        end

        def preview(actor:)
          service.preview(submission: @submission, actor: actor)
        rescue StandardError
          {state: :warning, error_code: :sync_unavailable}
        end

        def run(actor:, queue: nil, review_token: nil)
          job = service(queue: queue)
          if review_token
            confirmation = job.confirm(submission: @submission, actor: actor, review_token: review_token)
            return confirmation if confirmation.error_code
          end
          job.call(submission: @submission, actor: actor)
        end

        def service(queue: nil)
          client = RemoteClient.new(source: @source, api_key: @credential)
          settings = LinkedData.settings
          redis = Redis.new(host: settings.goo_redis_host, port: settings.goo_redis_port)
          local = {name: 'local', api: settings.rest_url_prefix,
            ui: own_origins.drop(1).find { |origin| origin.to_s.start_with?('https://') }}
          MetadataSync.new(source: @source, client: client, lock: RedisLock.new(redis: redis), queue: queue,
            portals: @portals + [local])
        end
        private :service

        def self.normalize_portals(value)
          entries = case value
                    when Array then value
                    when Hash then (value.key?(:name) || value.key?('name') ? [value] : value.values)
                    else [value]
                    end
          entries.flat_map do |entry|
            parsed = entry
            if entry.is_a?(String)
              begin
                parsed = JSON.parse(entry)
              rescue JSON::ParserError
                parsed = parse_legacy_portal(entry)
              end
            end
            next [] unless parsed.is_a?(Hash) || parsed.is_a?(Array)
            if parsed.is_a?(Array)
              normalize_portals(parsed)
            else
              [parsed.transform_keys(&:to_sym).select { |key, _| %i[name api ui apikey].include?(key) }]
            end
          end
        end

        def self.parse_legacy_portal(text)
          scanner = StringScanner.new(text)
          scanner.skip(/\s*/)
          return nil unless scanner.scan(/\{/)
          result = {}
          loop do
            scanner.skip(/\s*/)
            break if scanner.scan(/\}/)
            # Ruby 3.4 inspects symbol keys as {name: "x"} / {"light-color": "x"}; older Rubies as {:name=>"x"}.
            separated = false
            key = if scanner.scan(/([A-Za-z_]\w*):(?!:)/)
                    separated = true
                    scanner[1]
                  elsif scanner.scan(/:([A-Za-z_]\w*)/)
                    scanner[1]
                  else
                    scanner.scan(/:/)
                    token = scanner.scan(/"(?:\\.|[^"\\])*"/)
                    return nil unless token
                    separated = !scanner.scan(/:(?!:)/).nil?
                    JSON.parse(token)
                  end
            scanner.skip(/\s*/)
            return nil unless separated || scanner.scan(/=>/)
            scanner.skip(/\s*/)
            token = scanner.scan(/"(?:\\.|[^"\\])*"/)
            value = if token
                      JSON.parse(token)
                    elsif scanner.scan(/nil/)
                      nil
                    elsif scanner.scan(/true/)
                      true
                    elsif scanner.scan(/false/)
                      false
                    else
                      return nil
                    end
            result[key] = value
            scanner.skip(/\s*/)
            next if scanner.scan(/,/)
            return nil unless scanner.scan(/\}/)
            break
          end
          scanner.skip(/\s*/)
          scanner.eos? ? result : nil
        rescue JSON::ParserError
          nil
        end
        private_class_method :parse_legacy_portal

        private

        def catalog_portals
          catalog = LinkedData::Models::SemanticArtefactCatalog.where.include(:federated_portals).first
          catalog ? catalog.federated_portals : []
        end

        def own_origins
          settings = LinkedData.settings
          origins = [settings.rest_url_prefix]
          host = settings.ui_host.to_s
          origins.concat(host.match?(%r{\Ahttps?://}) ? [host] : ["https://#{host}", "http://#{host}"]) unless host.empty?
          origins
        end
      end
    end
  end
end
