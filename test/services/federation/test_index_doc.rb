require_relative 'test_helper'
require 'ontologies_linked_data'

class TestFederationIndexDoc < FederationUnitTest
  def setup
    @sync_setting = LinkedData.settings.enable_metadata_sync
    @record = LinkedData::Models::OntologySubmission.new(description: 'Indexed description',
      metadataSyncError: 'source_unavailable', metadataSyncRevision: 'internal-revision',
      metadataSyncSource: RDF::URI.new('https://canonical.example.org/ontologies/FED/submissions/8'))
    @record.id = RDF::URI.new('http://data.local.example.org/ontologies/FED/submissions/3')
  end

  def teardown
    LinkedData.settings.enable_metadata_sync = @sync_setting
  end

  def provenance_keys(doc)
    doc.keys.map(&:to_s).grep(/metadataSync/)
  end

  def test_disabled_sync_indexes_as_before_the_sync
    LinkedData.settings.enable_metadata_sync = false
    # Goo's own index_doc raises, so indexable_object builds the document as it did before the sync.
    assert_raises(NoMethodError) { @record.index_doc }
    doc = @record.indexable_object
    assert_empty provenance_keys(doc)
    assert(doc.any? { |key, value| key.to_s.start_with?('description') && value.to_s.include?('Indexed description') })
  end

  def test_enabled_sync_indexes_through_the_override_without_provenance
    LinkedData.settings.enable_metadata_sync = true
    doc = @record.index_doc
    assert_equal 'Indexed description', doc[:description]
    assert_empty provenance_keys(doc)
    assert_empty provenance_keys(@record.indexable_object)
  end
end