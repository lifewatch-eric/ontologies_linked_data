require 'net/http'
require 'json'
require 'openssl'
require_relative 'field_policy'

module LinkedData
  module Services
    module Federation
      class RemoteClient
        class Failure < StandardError
          attr_reader :error_code
          def initialize(error_code)
            @error_code = error_code
            super(error_code.to_s)
          end
        end

        def initialize(source:, api_key:, max_bytes: 2 * 1024 * 1024, http_factory: nil)
          @source = source
          @api_key = api_key
          @max_bytes = max_bytes
          @http_factory = http_factory || ->(uri) { Net::HTTP.new(uri.host, uri.port) }
        end

        def inspect
          "#<#{self.class.name}>"
        end

        # Partners (#850, 2 Dec 2026): follow the canonical portal's latest submission, whatever its number.
        def latest_submission
          get(URI("#{@source.ontology_url}/latest_submission"),
            display: (FieldPolicy::SYNC_FIELDS + [:submissionId, :pullLocation]).join(','), all_languages: true)
        end

        def ontology
          get(URI("#{@source.api_base}/ontologies/#{@source.acronym}"), display: 'acronym,viewingRestriction')
        end

        private

        def get(uri, display:, all_languages: false)
          raise Failure.new(:missing_source_credential) if @api_key.to_s.strip.empty?
          raise Failure.new(:invalid_source_configuration) unless uri.scheme == 'https'
          parameters = {
            display: display,
            display_links: false, display_context: false
          }
          parameters[:lang] = 'ALL' if all_languages
          uri.query = URI.encode_www_form(parameters)
          request = Net::HTTP::Get.new(uri)
          request['Accept'] = 'application/json'
          request['Authorization'] = 'apikey token=' + @api_key
          http = @http_factory.call(uri)
          http.use_ssl = true
          http.verify_mode = OpenSSL::SSL::VERIFY_PEER
          http.open_timeout = 10
          http.read_timeout = 25
          body = +''
          http.request(request) do |response|
            status = response.code.to_i
            raise Failure.new(:source_redirect_refused) if status.between?(300, 399)
            raise Failure.new(:source_unauthorized) if [401, 403].include?(status)
            raise Failure.new(:source_submission_missing) if status == 404
            raise Failure.new(:source_unavailable) unless status == 200
            media_type = response['Content-Type'].to_s.split(';').first.to_s.downcase
            unless media_type == 'application/json' || media_type.end_with?('+json')
              raise Failure.new(:invalid_source_metadata)
            end
            response.read_body do |chunk|
              raise Failure.new(:source_response_too_large) if body.bytesize + chunk.bytesize > @max_bytes
              body << chunk
            end
          end
          JSON.parse(body)
        rescue Failure
          raise
        rescue JSON::ParserError
          raise Failure.new(:invalid_source_metadata)
        rescue StandardError
          raise Failure.new(:source_unavailable)
        end
      end
    end
  end
end
