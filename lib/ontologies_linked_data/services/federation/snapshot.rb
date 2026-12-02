require_relative 'field_policy'
require_relative 'model_mapper'

module LinkedData
  module Services
    module Federation
      class Snapshot
        REQUIRED_FIELDS = %i[URI status description released contact].freeze
        Result = Struct.new(:values, :changed_fields, :cleared, :source_submission_id, :error_code, keyword_init: true) do # rubocop:disable Lint/StructNewOverride -- Named metadata map, not positional Struct values.
          def success?
            error_code.nil?
          end
        end

        def self.prepare(response:, previous:, mapper: nil, correspondence: :same_id)
          return failure(:submission_correspondence_required) unless correspondence == :same_id
          return failure(:invalid_source_metadata) unless response.is_a?(Hash)
          data = response.transform_keys(&:to_s)
          return failure(:incomplete_source_metadata) unless data['submissionId'].to_s.match?(/\A[1-9][0-9]*\z/)
          return failure(:incomplete_source_metadata) unless FieldPolicy::SYNC_FIELDS.all? { |field| data.key?(field.to_s) }

          values = FieldPolicy::SYNC_FIELDS.to_h do |field|
            value = data.fetch(field.to_s)
            [field, mapper ? mapper.call(field, value) : value]
          end
          return failure(:invalid_source_metadata) if REQUIRED_FIELDS.any? { |field| empty?(values[field]) }
          changed = FieldPolicy.changed_fields(previous, values)
          # Values the canonical portal does not have; logged so its curators can review them (#850).
          cleared = (changed - ModelMapper::GENERATED.keys).select { |field| empty?(values[field]) }
                      .to_h { |field| [field, previous[field]] }
          Result.new(values: values.freeze, changed_fields: changed.freeze, cleared: cleared.freeze,
                     source_submission_id: data['submissionId'].to_i)
        rescue StandardError
          # Remote payloads and mapper exceptions can contain secrets; expose a bounded code only.
          failure(:invalid_source_metadata)
        end

        def self.empty?(value)
          value.nil? || (value.respond_to?(:empty?) && value.empty?) ||
            (value.is_a?(String) && value.strip.empty?)
        end
        private_class_method :empty?

        def self.failure(code)
          Result.new(values: {}.freeze, changed_fields: [].freeze, cleared: {}.freeze, error_code: code)
        end
        private_class_method :failure
      end
    end
  end
end
