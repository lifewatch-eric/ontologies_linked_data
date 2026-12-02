require_relative 'test_helper'
require_relative '../../../lib/ontologies_linked_data/services/federation/snapshot'

class TestFederationSnapshot < FederationUnitTest
  Federation = LinkedData::Services::Federation
  def response
    Federation::FieldPolicy::SYNC_FIELDS.to_h { |f| [f.to_s, nil] }.merge(
      'submissionId' => 3, 'URI' => 'https://example.org/ontology', 'status' => 'production',
      'description' => 'Description', 'released' => '2024-01-01T00:00:00Z',
      'contact' => [{'name' => 'Curator', 'email' => 'curator@example.org'}],
      'deprecated' => false, 'notes' => [], 'pullLocation' => 'https://secret.invalid/?apikey=hidden'
    )
  end

  def prepare(data = response, **args)
    Federation::Snapshot.prepare(response: data, previous: {}, **args)
  end

  def test_complete_snapshot_only_selects_managed_fields
    snapshot = prepare
    assert snapshot.success?
    assert_equal 86, snapshot.values.size
    refute snapshot.values.key?(:pullLocation)
    refute snapshot.values.key?(:submissionId)
    assert_equal false, snapshot.values[:deprecated]
    assert_equal [], snapshot.values[:notes]
  end

  def test_any_canonical_submission_number_is_accepted_and_reported
    result = prepare(response.merge('submissionId' => 8))
    assert result.success?
    assert_equal 8, result.source_submission_id
  end

  def test_missing_source_id_rejects_all_values
    result = prepare(response.merge('submissionId' => nil))
    refute result.success?
    assert_equal :incomplete_source_metadata, result.error_code
    assert_empty result.values
  end

  def test_missing_field_is_incomplete_not_a_clear
    data = response
    data.delete('abstract')
    result = prepare(data)
    refute result.success?
    assert_equal :incomplete_source_metadata, result.error_code
    assert_empty result.values
  end

  def test_invalid_required_clear_rejects_entire_snapshot
    %w[URI description status released contact].each do |field|
      [nil, '', []].each do |empty|
        result = prepare(response.merge(field => empty))
        refute result.success?, field
        assert_empty result.values
      end
    end
  end

  def test_optional_nil_is_an_explicit_clear
    result = Federation::Snapshot.prepare(response: response, previous: {abstract: 'old'})
    assert result.success?
    assert_nil result.values[:abstract]
    assert_includes result.changed_fields, :abstract
  end

  def test_normalizes_before_diff_and_rejects_mapper_failure
    result = prepare(mapper: ->(field, value) { raise ArgumentError if field == :contact; value })
    refute result.success?
    assert_equal :invalid_source_metadata, result.error_code
    assert_empty result.values
  end

  def test_malformed_response_is_rejected
    [nil, [], 'string', {'error' => 'remote secret'}].each do |data|
      result = prepare(data)
      refute result.success?
      assert_empty result.values
      refute_match(/remote secret/, result.inspect)
    end
  end

  def test_known_ambiguous_correspondence_is_not_remapped
    result = prepare(correspondence: :ambiguous)
    refute result.success?
    assert_equal :submission_correspondence_required, result.error_code
    assert_empty result.values
  end

  def test_false_and_zero_are_not_required_empty_values
    result = prepare(response.merge('deprecated' => 0))
    assert result.success?
    assert_equal 0, result.values[:deprecated]
  end
end
