require_relative 'test_helper'
require 'json'
require_relative '../../../lib/ontologies_linked_data/services/federation/field_policy'

class TestFederationFieldPolicy < FederationUnitTest
  Policy = LinkedData::Services::Federation::FieldPolicy

  def test_matches_reviewed_spreadsheet
    spec = JSON.parse(File.read(File.expand_path('../../data/federation_fields.json', __dir__)))
    assert_equal spec.fetch('sync').sort, Policy::SYNC_FIELDS.map(&:to_s).sort
    assert_equal spec.fetch('local').sort, Policy::LOCAL_FIELDS.map(&:to_s).sort
    assert_equal 86, Policy::SYNC_FIELDS.size
    assert_equal 16, Policy::LOCAL_FIELDS.size
    assert_empty Policy::SYNC_FIELDS & Policy::LOCAL_FIELDS
  end

  def test_model_reads_the_same_markers
    require 'ontologies_linked_data'
    model = LinkedData::Models::OntologySubmission
    marked = model.attributes(:all).select { |field| model.attribute_settings(field)[:syncedFromCanonical] == true }
    assert_equal Policy::SYNC_FIELDS.sort, marked.sort
  end

  def test_selected_fields_exist_in_submission_model
    model = File.read(File.expand_path('../../../lib/ontologies_linked_data/models/ontology_submission.rb', __dir__))
    attributes = model.scan(/attribute\s+:(\w+)/).flatten.map(&:to_sym)
    assert_empty Policy::SYNC_FIELDS - attributes
  end

  def test_sync_is_off_unless_configured
    refute LinkedData::Services::Federation.enabled?
  end

  def test_excludes_local_identity_and_file_fields
    %i[submissionId pullLocation hasOntologyLanguage hasPriorVersion uploadFilePath metrics].each do |field|
      refute Policy.managed?(field)
    end
    assert Policy.managed?('hasCreator')
    assert Policy.managed?(:prefLabelProperty)
  end

  def test_diff_preserves_false_zero_and_explicit_empty_values
    previous = {description: 'Before', deprecated: true, notes: ['note'], submissionId: 1}
    candidate = {description: '', deprecated: false, notes: [], submissionId: 99}
    assert_equal %i[deprecated description notes], Policy.changed_fields(previous, candidate).sort
    assert_equal [:deprecated], Policy.changed_fields({deprecated: false}, {deprecated: 0})
  end

  def test_semantically_identical_lists_do_not_trigger_reprocessing
    assert_empty Policy.changed_fields({keywords: ['a', 'b']}, {'keywords' => ['b', 'a']})
    assert_empty Policy.changed_fields({description: 'same'}, {description: 'same'})
  end

  def test_only_existing_eight_settings_require_reprocessing
    assert_equal 8, Policy::REPROCESS_FIELDS.size
    assert Policy.requires_reprocessing?([:prefLabelProperty])
    refute Policy.requires_reprocessing?([:description, :createdProperty])
  end
end
