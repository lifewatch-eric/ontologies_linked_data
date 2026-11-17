require_relative 'integration_helper'
require_relative '../../../lib/ontologies_linked_data/services/federation/model_mapper'

class TestFederationModelReferences < FederationIntegrationTest
  Mapper = LinkedData::Services::Federation::ModelMapper

  def test_contact_mapping_stages_without_writing_and_reuses_saved_records
    @mapper = Mapper.new(source: @source)
    email = SecureRandom.hex(6) + '@example.org'
    values = @mapper.call(:contact, [{'name' => 'Contact', 'email' => email, '@id' => 'https://foreign.example/contact/1'}])
    refute values.first.persistent?
    assert_nil LinkedData::Models::Contact.where(email: email).first
    @mapper.save_pending!
    assert values.first.persistent?
    @created << values.first
    other = Mapper.new(source: @source)
    assert_equal values.first.id, other.call(:contact, [{'name' => 'Contact', 'email' => email}]).first.id
    assert_empty other.pending_records
  end

  def test_invalid_contact_does_not_save_partial_data
    @mapper = Mapper.new(source: @source)
    assert_raises(ArgumentError) { @mapper.call(:contact, [{'name' => 'No email'}]) }
    assert_equal 0, @mapper.pending_records.size
  end

  def test_agent_uses_local_creator_and_deduplicates_by_source_identity
    owner = actor
    @mapper = Mapper.new(source: @source, actor: owner)
    source_id = 'https://canonical.example.org/agents/' + SecureRandom.hex(6)
    value = {'@id' => source_id, 'name' => 'Source Person', 'agentType' => 'person',
             'creator' => 'https://canonical.example.org/users/foreign'}
    agent = @mapper.call(:hasCreator, [value]).first
    assert_equal owner.id, agent.creator.id
    refute_equal source_id, agent.id.to_s
    refute agent.persistent?
    @mapper.save_pending!
    @created << agent
    other = Mapper.new(source: @source, actor: owner)
    assert_equal agent.id, other.call(:hasCreator, [value]).first.id
    assert_empty other.pending_records
  end

  def test_foreign_user_is_not_imported_when_actor_missing
    @mapper = Mapper.new(source: @source)
    value = {'@id' => 'https://canonical.example.org/agents/1', 'name' => 'Person', 'agentType' => 'person'}
    assert_raises(ArgumentError) { @mapper.call(:hasCreator, [value]) }
    assert_empty @mapper.pending_records
  end

  def test_rollback_removes_only_new_unreferenced_records
    @mapper = Mapper.new(source: @source)
    email = SecureRandom.hex(6) + '@example.org'
    @mapper.call(:contact, [{'name' => 'Rollback', 'email' => email}])
    @mapper.save_pending!
    @mapper.rollback!
    assert_nil LinkedData::Models::Contact.where(email: email).first
  end

  def test_agents_with_shared_identifier_reuse_local_identity_without_overwriting_it
    owner = actor
    identifier = LinkedData::Models::AgentIdentifier.new(notation: '03yrm5c26', schemaAgency: 'ROR', creator: owner)
    identifier.save
    @created << identifier
    existing = LinkedData::Models::Agent.new(name: 'Local organization', agentType: 'organization', creator: owner, identifiers: [identifier])
    existing.save
    @created << existing
    @mapper = Mapper.new(source: @source, actor: owner)
    value = {'@id' => 'https://canonical.example.org/agents/' + SecureRandom.hex(6), 'name' => 'Foreign name',
             'agentType' => 'organization', 'identifiers' => [{'schemaAgency' => 'ROR', 'notation' => '03yrm5c26'},
               {'schemaAgency' => 'ORCID', 'notation' => '0000-0001-2345-6789'}]}
    mapped = @mapper.call(:publisher, [value]).first
    assert_equal existing.id, mapped.id
    assert_equal 'Local organization', mapped.name
    assert_empty @mapper.pending_records
  end

  def test_affiliation_and_identifier_are_staged_with_local_ownership
    owner = actor
    @mapper = Mapper.new(source: @source, actor: owner)
    prefix = 'https://canonical.example.org/agents/' + SecureRandom.hex(6)
    value = {'@id' => prefix + '-person', 'name' => 'Person', 'agentType' => 'person',
             'affiliations' => [{'@id' => prefix + '-org', 'name' => 'Organization', 'agentType' => 'organization'}]}
    mapped = @mapper.call(:hasCreator, [value]).first
    assert_equal owner.id, mapped.affiliations.first.creator.id
    assert_equal 'organization', mapped.affiliations.first.agentType
    @mapper.save_pending!
    assert mapped.persistent?
    assert mapped.affiliations.first.persistent?
  end

  def test_circular_affiliation_fails_without_saving
    @mapper = Mapper.new(source: @source, actor: actor)
    value = {'@id' => 'https://canonical.example.org/agents/cycle', 'name' => 'Cycle', 'agentType' => 'organization'}
    value['affiliations'] = [value]
    assert_raises(ArgumentError) { @mapper.call(:publisher, [value]) }
    assert_empty @mapper.pending_records
  end

  def test_reference_save_failure_after_write_is_tracked_for_cleanup
    @mapper = Mapper.new(source: @source)
    email = SecureRandom.hex(6) + '@example.org'
    record = @mapper.call(:contact, [{'name' => 'Failed save', 'email' => email}]).first
    writer = record.method(:save)
    record.define_singleton_method(:save) { |*args| writer.call(*args); raise IOError, 'index failed after write' }
    assert_raises(IOError) { @mapper.save_pending! }
    @mapper.rollback!
    assert_nil LinkedData::Models::Contact.where(email: email).first
  end
end
