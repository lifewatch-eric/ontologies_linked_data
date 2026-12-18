require_relative 'integration_helper'

class TestFederationEditPolicy < FederationIntegrationTest
  Federation = LinkedData::Services::Federation

  def setup
    super
    @record = LinkedData::Models::OntologySubmission.new(description: 'Canonical description', deprecated: false)
    @record.description = {'en' => 'Canonical description', 'fr' => 'Description canonique'}
    @context = Struct.new(:source) { def managed?; true; end }.new(@source)
  end

  def test_unchanged_echo_is_removed_and_local_fields_remain
    params = {'description' => {'en' => 'Canonical description', 'fr' => 'Description canonique'}, 'hasOntologyLanguage' => 'OWL'}
    assert_equal({'hasOntologyLanguage' => 'OWL'}, Federation::EditPolicy.filter(@record, params, context: @context))
  end

  def test_managed_change_rejects_entire_update_including_detach_attempt
    assert_raises(Federation::EditPolicy::Rejected) do
      Federation::EditPolicy.filter(@record, {'description' => 'Different', 'pullLocation' => ''}, context: @context)
    end
  end

  def test_uri_alias_cannot_bypass_canonical_metadata_protection
    @record.URI = RDF::URI.new('https://example.org/original')
    assert_raises(Federation::EditPolicy::Rejected) do
      Federation::EditPolicy.filter(@record, {'uri' => 'https://example.org/changed'}, context: @context)
    end
    assert_equal({}, Federation::EditPolicy.filter(@record,
      {'uri' => 'https://example.org/original'}, context: @context))
  end

  def test_disabled_sync_leaves_canonical_fields_editable_but_provenance_protected
    LinkedData.settings.enable_metadata_sync = false
    assert_equal({'description' => 'Local edit'}, Federation::EditPolicy.filter(@record, {'description' => 'Local edit'}, context: @context))
    assert_raises(Federation::EditPolicy::Rejected) do
      Federation::EditPolicy.filter(@record, {'metadataSyncApprovedSource' => 'https://forged.example.org'}, context: @context)
    end
  end

  def test_provenance_is_never_caller_writable_even_on_local_submissions
    local = Struct.new(:source) { def managed?; false; end }.new(@source)
    assert_raises(Federation::EditPolicy::Rejected) do
      Federation::EditPolicy.filter(@record, {'metadataSyncSource' => 'https://forged.example.org'}, context: local)
    end
  end

  def test_newly_attached_source_cannot_be_used_to_write_managed_fields
    local = Struct.new(:source) { def managed?; false; end }.new(@source)
    attached = @context
    assert_raises(Federation::EditPolicy::Rejected) do
      Federation::EditPolicy.filter(@record, {'description' => 'Different'}, context: local, proposed_context: attached)
    end
  end
end
