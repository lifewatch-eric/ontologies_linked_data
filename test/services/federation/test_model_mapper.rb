require_relative 'test_helper'
require 'ontologies_linked_data'
require_relative '../../../lib/ontologies_linked_data/services/federation/model_mapper'

class TestFederationModelMapper < FederationUnitTest
  def setup
    source = LinkedData::Services::Federation::SourceResolver.resolve(
      pull_location: 'https://canonical.example.org/ontologies/A/download',
      portals: [{name: 'Canonical', api: 'https://canonical.example.org', ui: 'https://canonical.example.org'}],
      local_origin: 'https://local.example.org'
    )
    @mapper = LinkedData::Services::Federation::ModelMapper.new(source: source)
  end

  def test_uri_and_date_values_use_model_types
    assert_instance_of RDF::URI, @mapper.call(:URI, 'https://example.org/ontology')
    assert_equal 'https://example.org/ontology', @mapper.call(:URI, 'https://example.org/ontology').to_s
    assert_instance_of DateTime, @mapper.call(:released, '2024-01-01T00:00:00Z')
    assert_equal '2024-01-01T00:00:00+00:00', @mapper.call(:released, '2024-01-01T02:00:00+02:00').to_s
  end

  def test_list_iris_keep_their_original_hosts
    values = @mapper.call(:identifier, ['https://outside.example.org/ontology'])
    assert_equal ['https://outside.example.org/ontology'], values.map(&:to_s)
    assert_instance_of RDF::URI, values.first
  end

  def test_explicit_optional_clear_survives
    assert_nil @mapper.call(:abstract, nil)
    assert_equal [], @mapper.call(:keywords, [])
    assert_equal false, @mapper.call(:deprecated, false)
    assert_equal [], @mapper.call(:keywords, nil)
    assert_nil @mapper.call(:homepage, '')
  end

  def test_rejects_invalid_types_before_save
    [[:deprecated, 'false'], [:deprecated, 0], [:released, 'nonsense'], [:URI, 'not an IRI'], [:identifier, 'https://example.org']].each do |field, value|
      assert_raises(ArgumentError) { @mapper.call(field, value) }
    end
  end

  def test_local_fields_cannot_be_mapped
    assert_raises(ArgumentError) { @mapper.call(:submissionId, 9) }
    assert_raises(ArgumentError) { @mapper.call(:creator, 'foreign-user') }
  end

  # AgroPortal (lang=ALL) wraps untagged typed values as {"@none" => value}.
  def test_untagged_typed_values_from_all_language_responses_map_like_plain_values
    assert_equal 'https://example.org/home', @mapper.call(:homepage, {'@none' => 'https://example.org/home'}).to_s
    assert_instance_of RDF::URI, @mapper.call(:hasLicense, {'@none' => 'https://example.org/license'})
    assert_equal ['https://example.org/pub'], @mapper.call(:publication, {'@none' => ['https://example.org/pub']}).map(&:to_s)
    assert_raises(ArgumentError) { @mapper.call(:homepage, {'en' => 'https://example.org/home'}) }
  end

  def test_multilingual_description_is_retained
    values = {'en' => 'English', 'fr' => 'Francais'}
    assert_equal values, @mapper.call(:description, values)
    assert_raises(ArgumentError) { @mapper.call(:URI, values) }
  end

  def test_sync_provenance_is_local_model_state
    %i[metadataSyncedAt metadataSyncSource metadataSyncError].each do |field|
      assert_includes LinkedData::Models::OntologySubmission.attributes, field
      refute LinkedData::Services::Federation::FieldPolicy.managed?(field)
    end
  end

  def test_internal_revision_is_not_serialized
    record = LinkedData::Models::OntologySubmission.new(metadataSyncRevision: 'internal-revision',
      metadataSyncApprovedSource: RDF::URI.new('https://canonical.example.org/ontologies/A/submissions/3'))
    record.id = RDF::URI.new('http://local.example.org/ontologies/A/submissions/3')
    json = JSON.parse(LinkedData::Serializers::JSON.serialize(record, only: [:metadataSyncRevision, :metadataSyncApprovedSource],
      params: {'display_links' => 'false', 'display_context' => 'false'}))
    refute json.key?('metadataSyncRevision')
    refute json.key?('metadataSyncApprovedSource')
  end
end
