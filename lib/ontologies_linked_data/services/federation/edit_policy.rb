require_relative 'context'

module LinkedData
  module Services
    module Federation
      module EditPolicy
        class Rejected < StandardError
          def initialize
            super('Canonical metadata and synchronization provenance cannot be edited here')
          end
        end

        def self.filter(record, params, context:, proposed_context: nil)
          raise Rejected if params.keys.any? { |key| MetadataSync::PROVENANCE_FIELDS.include?(key.to_sym) }
          return params unless Federation.enabled? && (context.managed? || proposed_context&.managed?)
          mapper = ModelMapper.new(source: context.source)
          params.reject do |field, value|
            next false unless FieldPolicy.managed?(field)
            previous = FieldPolicy.read(record, field)
            range = LinkedData::Models::OntologySubmission.range(FieldPolicy.canonical_field(field))
            unchanged = if range
                          references_equal?(range, previous, value)
                        else
                          FieldPolicy.changed_fields({field => previous}, {field => mapper.call(field, value)}).empty?
                        end
            raise Rejected unless unchanged
            true
          end
        rescue ArgumentError
          raise Rejected
        end

        def self.references_equal?(range, previous, supplied)
          actual = Array(previous)
          input = Array(supplied)
          return false unless actual.length == input.length
          if range == LinkedData::Models::Contact && input.all? { |value| value.is_a?(Hash) }
            expected = actual.map do |record|
              record.bring(:name, :email) if record.respond_to?(:bring)
              [record.name, record.email]
            end.sort
            received = input.map do |value|
              data = value.transform_keys(&:to_s)
              return false unless (data.keys - %w[name email id @id]).empty?
              [data['name'], data['email']]
            end.sort
            expected == received
          else
            ids = input.map do |value|
              return false if value.is_a?(Hash)
              value.to_s
            end
            actual.map { |record| record.id.to_s }.sort == ids.sort
          end
        end
        private_class_method :references_equal?
      end
    end
  end
end
