require 'json'

module LinkedData
  module Services
    module Federation
      def self.enabled?
        defined?(LinkedData.settings) && LinkedData.settings.enable_metadata_sync == true
      end

      module FieldPolicy
        # Reviewed issue #850 spreadsheet; submission identity and artifacts stay local.
        SYNC_FIELDS = %i[
          endpoint uriLookupEndpoint openSearchDescription repository mailingList toDoList
          associatedMedia depiction logo contact publisher hasCreator
          hasContributor prefLabelProperty definitionProperty synonymProperty authorProperty classType
          hierarchyProperty obsoleteProperty obsoleteParent createdProperty modifiedProperty URI
          versionIRI version status deprecated hasFormalityLevel hasOntologySyntax
          naturalLanguage isOfType identifier description homepage documentation
          notes keywords hiddenLabel alternative abstract publication
          bugDatabase hasLicense useGuidelines morePermissions copyrightHolder released
          valid hasDomain coverage example conformsToKnowledgeRepresentationParadigm usedOntologyEngineeringMethodology
          usedOntologyEngineeringTool accrualMethod accrualPeriodicity accrualPolicy competencyQuestion wasGeneratedBy
          wasInvalidatedBy isFormatOf hasFormat source includedInDataCatalog hasPart
          ontologyRelatedTo similarTo comesFromTheSameDomain isAlignedTo isBackwardCompatibleWith isIncompatibleWith
          hasDisparateModelling hasDisjunctionsWith generalizes useImports explanationEvolution usedBy
          workTranslation translationOfWork uriRegexPattern preferredNamespaceUri preferredNamespacePrefix exampleIdentifier
          keyClasses metadataVoc
        ].freeze
        LOCAL_FIELDS = %i[
          pullLocation submissionId submissionStatus uploadFilePath diffFilePath masterFileName
          ontology dataDump csvDump metrics missingImports creationDate
          modificationDate curatedOn hasOntologyLanguage hasPriorVersion
        ].freeze
        REPROCESS_FIELDS = %i[
          prefLabelProperty definitionProperty synonymProperty authorProperty
          classType hierarchyProperty obsoleteProperty obsoleteParent
        ].freeze

        def self.managed?(field)
          SYNC_FIELDS.include?(canonical_field(field))
        end

        def self.canonical_field(field)
          field.to_s == 'uri' ? :URI : field.to_sym
        end

        def self.read(record, field)
          field = canonical_field(field)
          getter = record.method(field)
          value = getter.parameters == [[:rest, :args]] ? getter.call(include_languages: true) : getter.call
          value.is_a?(Hash) && value.keys.map(&:to_s) == ['@none'] ? value.values.first : value
        end

        def self.with_all_languages
          previous = RequestStore.store[:requested_lang]
          RequestStore.store[:requested_lang] = :ALL
          yield
        ensure
          RequestStore.store[:requested_lang] = previous
        end

        def self.requires_reprocessing?(fields)
          (fields.map(&:to_sym) & REPROCESS_FIELDS).any?
        end

        def self.changed_fields(previous, candidate)
          old = previous.transform_keys { |field| canonical_field(field) }
          candidate.transform_keys { |field| canonical_field(field) }.filter_map do |field, value|
            field if managed?(field) && canonical(old[field]) != canonical(value)
          end
        end

        def self.same_value?(left, right)
          canonical(left) == canonical(right)
        end

        def self.canonical(value)
          case value
          when Array
            value.map { |v| canonical(v) }.sort_by { |v| JSON.generate(v) }
          when Hash
            value.transform_keys(&:to_s).sort.to_h.transform_values { |v| canonical(v) }
          when String, Numeric, NilClass, TrueClass, FalseClass
            value
          else
            value.respond_to?(:id) ? value.id.to_s : value.to_s
          end
        end
        private_class_method :canonical
      end
    end
  end
end
