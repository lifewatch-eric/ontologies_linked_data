require_relative 'test_helper'
require 'ostruct'
require_relative '../../../lib/ontologies_linked_data/services/federation/context'

class TestFederationContext < FederationUnitTest
  Federation = LinkedData::Services::Federation
  Record = Struct.new(:pullLocation, :submissionId, :ontology, :metadataSyncedAt, :metadataSyncSource, :metadataSyncError, :metadataSyncApprovedSource)

  def setup
    @portal = {name: 'Canonical', ui: 'https://canonical.example.org', api: 'https://api.example.org', apikey: 'private-key'}
    @record = Record.new('https://canonical.example.org/ontologies/A/download?apikey=old-secret', 3, OpenStruct.new(acronym: 'LOCAL'))
  end

  def context(portals = [@portal])
    Federation::Context.new(@record, portals: portals, local_origins: ['https://local.example.org'])
  end

  def test_configured_source_is_managed_and_public_state_is_credential_free
    value = context
    assert value.managed?
    status = value.status
    assert_equal 86, status[:managed_fields].size
    assert_equal :submission_correspondence_required, status[:error_code]
    assert_equal 'A', status[:source][:acronym]
    refute_match(/private-key|old-secret|apikey/, JSON.generate(status))
    refute_match(/private-key|old-secret/, value.inspect)
  end

  def test_missing_key_does_not_unlock_managed_metadata
    @portal.delete(:apikey)
    assert context.managed?
    assert_equal :missing_source_credential, context.status[:error_code]
  end

  def test_local_and_external_records_are_not_managed
    @record.pullLocation = 'https://local.example.org/ontologies/A/download'
    refute context.managed?
    assert_equal :local, context.status[:state]
    @record.pullLocation = 'https://files.example.org/A.owl'
    refute context.managed?
    assert_empty context.status[:managed_fields]
  end

  def test_approval_is_independent_of_success_and_bound_to_canonical_ontology
    @record.metadataSyncedAt = '2024-01-01T00:00:00Z'
    @record.metadataSyncSource = 'https://api.example.org/ontologies/A/submissions/3'
    assert_equal :unverified, context.correspondence
    # Approvals stored before 2 Dec 2026 name a numbered submission and need one re-confirmation.
    @record.metadataSyncApprovedSource = @record.metadataSyncSource
    assert_equal :unverified, context.correspondence
    @record.metadataSyncApprovedSource = 'https://api.example.org/ontologies/A'
    @record.metadataSyncedAt = nil
    assert_equal :same_id, context.correspondence
    @portal[:apikey] = 'rotated-fixture-key'
    assert_equal :same_id, context.correspondence
    @record.submissionId = 4
    assert_equal :same_id, context.correspondence
  end

  def test_parses_json_and_existing_ruby_hash_literal_without_evaluation
    ruby31 = '{:name=>"Canonical", :ui=>"https://canonical.example.org", :api=>"https://api.example.org", :apikey=>"private-key"}'
    ruby34 = '{name: "Canonical", ui: "https://canonical.example.org", api: "https://api.example.org", apikey: "private-key"}'
    ruby34_strings = '{"name" => "Canonical", "ui" => "https://canonical.example.org", "api" => "https://api.example.org", "apikey" => "private-key"}'
    [JSON.generate(@portal), @portal.inspect, ruby31, ruby34, ruby34_strings].each do |serialized|
      value = context([serialized])
      assert value.managed?
      assert_equal 'A', value.source.acronym
    end
    assert_empty Federation::Context.normalize_portals(['Kernel.system("danger")'])
  end

  def test_untrusted_stored_error_is_not_exposed
    @record.metadataSyncedAt = '2024-01-01T00:00:00Z'
    @record.metadataSyncSource = 'https://api.example.org/ontologies/A/submissions/3'
    @record.metadataSyncApprovedSource = 'https://api.example.org/ontologies/A'
    @record.metadataSyncError = 'private remote body'
    assert_equal :sync_failed, context.status[:error_code]
    refute_match(/private remote body/, JSON.generate(context.status))
  end

  def test_missing_catalog_does_not_unlock_previously_synchronized_fields
    @record.metadataSyncedAt = '2024-01-01T00:00:00Z'
    @record.metadataSyncSource = 'https://api.example.org/ontologies/A/submissions/3'
    assert context([]).managed?
    assert_equal :source_unavailable, context([]).status[:error_code]
    assert_equal 86, context([]).status[:managed_fields].size
  end
end
