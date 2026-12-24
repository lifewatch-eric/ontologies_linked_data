require_relative 'integration_helper'
require_relative '../../../lib/ontologies_linked_data/services/federation/metadata_sync'

class TestFederationMetadataSync < FederationIntegrationTest
  Federation = LinkedData::Services::Federation
  Client = Struct.new(:data, :failure, :visibility, :calls) do
    def ontology
      {'viewingRestriction' => visibility || 'public'}
    end
    def latest_submission
      self.calls = calls.to_i + 1
      raise failure if failure
      data
    end
  end

  def setup
    super
    LinkedData::Models::OntologyFormat.init_enum
    LinkedData::Models::SubmissionStatus.init_enum
    LinkedData::Models::OntologyType.init_enum
    @owner = actor
    acronym = 'FED' + SecureRandom.hex(4).upcase
    @ontology = LinkedData::Models::Ontology.new(acronym: acronym, name: acronym, administeredBy: [@owner], summaryOnly: true, viewingRestriction: 'public')
    @ontology.save
    @created << @ontology
    @contact = LinkedData::Models::Contact.new(name: 'Local Contact', email: SecureRandom.hex(5) + '@example.org')
    @contact.save
    @created << @contact
    @submission = LinkedData::Models::OntologySubmission.new(
      ontology: @ontology, submissionId: 3, URI: RDF::URI.new('https://example.org/' + acronym),
      hasOntologyLanguage: LinkedData::Models::OntologyFormat.find('OWL').first,
      released: DateTime.iso8601('2024-01-01T00:00:00Z'), status: 'production',
      contact: [@contact], description: 'Local description',
      includedInDataCatalog: [RDF::URI.new(LinkedData.settings.rest_url_prefix)],
      pullLocation: RDF::URI.new('https://canonical.example.org/ontologies/A/download'))
    @submission.save
    @created << @submission
    @submission.bring_remaining
    @submission.metadataSyncApprovedSource = RDF::URI.new(@source.ontology_url)
    @submission.save
    @data = JSON.parse(LinkedData::Serializers::JSON.serialize(@submission,
      only: Federation::FieldPolicy::SYNC_FIELDS + [:submissionId, :pullLocation],
      params: {'display_links' => 'false', 'display_context' => 'false'}))
    @client = Client.new(@data)
    @queued = []
    @redis = Redis.new(host: 'federation-850-redis-ut', port: 6379)
    @lock = Federation::RedisLock.new(redis: @redis)
  end

  def service
    Federation::MetadataSync.new(source: @source, client: @client, lock: @lock,
      queue: ->(submission) { @queued << submission.id.to_s })
  end

  def sync(**args)
    service.call(submission: @submission, actor: @owner, correspondence: :same_id, **args)
  end

  def fresh
    Federation::FieldPolicy.with_all_languages do
      LinkedData::Models::OntologySubmission.find(@submission.id).include(LinkedData::Models::OntologySubmission.attributes).first
    end
  end

  def test_disabled_sync_is_the_default_and_changes_nothing_at_any_entry_point
    refute @sync_setting
    @data['description'] = 'Must not arrive while disabled'
    LinkedData.settings.enable_metadata_sync = false
    assert_equal :sync_disabled, sync.error_code
    assert_equal :sync_disabled, service.confirm(submission: @submission, actor: @owner, review_token: 'any').error_code
    assert_equal :sync_disabled, service.preview(submission: @submission, actor: @owner)[:error_code]
    assert_equal 0, @client.calls.to_i
    stored = fresh
    assert_equal 'Local description', stored.description
    assert_nil stored.metadataSyncError
    assert_nil stored.metadataSyncedAt
    assert_nil Federation::WriteReservation.new.state.owner
  end

  def test_description_only_sync_updates_existing_record_and_provenance
    @data['description'] = 'Canonical description'
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal ['description'], result.changed_fields.map(&:to_s)
    assert_equal 'Canonical description', fresh.description
    document = LinkedData::Models::OntologySubmission.search("resource_id:\"#{@submission.id}\"")['response']['docs'].first
    assert_equal 'Canonical description', document['description_text']
    assert_equal @ontology.acronym, document['ontology_acronym_text']
    assert_equal 'public', document['ontology_viewingRestriction_t']
    assert_equal 3, fresh.submissionId
    assert_equal @source.submission_url(3), fresh.metadataSyncSource.to_s
    refute_nil fresh.metadataSyncedAt
    assert_empty @queued
  end

  def test_source_timezone_offsets_use_the_store_utc_representation
    @data['released'] = '2024-01-01T02:00:00+02:00'
    @data['description'] = 'Canonical offset description'
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal ['description'], result.changed_fields.map(&:to_s)
    @data['released'] = '2025-01-01T02:00:00+02:00'
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal ['released'], result.changed_fields.map(&:to_s)
    assert_equal '2025-01-01T00:00:00+00:00', fresh.released.to_s
    assert_empty @queued
  end

  def test_changed_processing_setting_queues_once_and_no_change_does_not
    @data['prefLabelProperty'] = 'https://example.org/preferredLabel'
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal [@submission.id.to_s], @queued
    result = sync
    assert result.success?, result.error_code.to_s
    assert_empty result.changed_fields
    assert_equal 1, @queued.size
  end

  def test_timeout_preserves_last_success_and_does_not_expose_remote_error
    stamp = DateTime.iso8601('2024-02-01T00:00:00Z')
    @submission.metadataSyncedAt = stamp
    @submission.save
    @client.failure = RuntimeError.new('private token should never escape')
    result = sync
    refute result.success?
    assert_equal 'Local description', fresh.description
    assert_equal stamp, fresh.metadataSyncedAt
    refute_match(/private token/, result.inspect)
    assert_empty @queued
  end

  def test_invalid_snapshot_is_rejected_without_partial_changes
    @data['description'] = ''
    @data['version'] = 'should not persist'
    result = sync
    refute result.success?
    assert_equal 'Local description', fresh.description
    refute_equal 'should not persist', fresh.version
    assert_nil fresh.metadataSyncedAt
  end

  def test_private_source_cannot_publish_into_public_consumer
    @client.visibility = 'private'
    @data['description'] = 'Private source description'
    result = sync
    refute result.success?
    assert_equal :source_visibility_conflict, result.error_code
    assert_equal 'Local description', fresh.description
    assert_equal 0, @client.calls.to_i
  end

  def test_unverified_legacy_correspondence_remains_an_open_gate
    @submission.metadataSyncApprovedSource = nil
    @submission.save
    result = service.call(submission: @submission, actor: @owner)
    refute result.success?
    assert_equal :submission_correspondence_required, result.error_code
    assert_equal 0, @client.calls.to_i
    assert_equal 'Local description', fresh.description
    assert_nil fresh.metadataSyncedAt
    assert_equal 'https://canonical.example.org/ontologies/A', fresh.metadataSyncSource.to_s
    assert Federation::Context.new(fresh, portals: [], local_origins: ['https://local.example.org']).managed?
  end

  def test_source_change_during_fetch_does_not_get_overwritten
    sub = @submission
    data = @data
    @client.define_singleton_method(:latest_submission) do
      sub.pullLocation = RDF::URI.new('https://files.example.org/changed.owl')
      sub.save
      data.merge('description' => 'Should not persist')
    end
    result = sync
    refute result.success?
    assert_equal :source_changed, result.error_code
    assert_equal 'Local description', fresh.description
    assert_equal 'https://files.example.org/changed.owl', fresh.pullLocation.to_s
  end

  def test_save_failure_after_database_write_restores_previous_metadata
    @data['description'] = 'Should be rolled back'
    job = service
    writer = job.method(:persist)
    raised = false
    job.define_singleton_method(:persist) do |record, **options|
      value = writer.call(record, **options)
      if options[:publish] && !raised
        raised = true
        raise IOError, 'failure after metadata write'
      end
      value
    end
    result = job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    assert raised
    refute result.success?
    assert_equal 'Local description', fresh.description
    assert_nil fresh.metadataSyncedAt
    assert_equal 'https://canonical.example.org/ontologies/A', fresh.metadataSyncSource.to_s
    assert Federation::Context.new(fresh, portals: [], local_origins: ['https://local.example.org']).managed?
    assert_empty @queued
  end

  def test_queue_failure_rolls_back_metadata_and_success_timestamp
    @data['prefLabelProperty'] = 'https://example.org/changed'
    previous = fresh.prefLabelProperty
    job = Federation::MetadataSync.new(source: @source, client: @client, lock: @lock,
      queue: ->(_sub) { raise 'queue private diagnostic' })
    result = job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    refute result.success?
    assert_equal previous, fresh.prefLabelProperty
    assert_nil fresh.metadataSyncedAt
    refute_match(/private diagnostic/, result.inspect)
  end

  def test_lost_lease_keeps_previous_metadata
    @data['description'] = 'Should not persist'
    lock = Object.new
    lock.define_singleton_method(:synchronize) do |_key, &block|
      lease = Object.new
      lease.define_singleton_method(:held?) { false }
      block.call(lease)
    end
    job = Federation::MetadataSync.new(source: @source, client: @client, lock: lock)
    result = job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    refute result.success?
    assert_equal :sync_lock_lost, result.error_code
    assert_equal 'Local description', fresh.description
    assert_nil fresh.metadataSyncedAt
  end

  def test_private_source_keeps_private_consumer_visibility
    @ontology.viewingRestriction = 'private'
    @ontology.save
    @client.visibility = 'private'
    @data['description'] = 'Private metadata'
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal 'private', fresh.ontology.bring(:viewingRestriction).viewingRestriction
    assert_equal 'Private metadata', fresh.description
  end

  def test_multilingual_metadata_is_preserved_and_second_sync_is_unchanged
    @data['description'] = {'en' => 'English description', 'fr' => 'Description francaise'}
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal @data['description'], fresh.description(include_languages: true).transform_keys(&:to_s)
    result = sync
    assert result.success?, result.error_code.to_s
    assert_empty result.changed_fields
  end

  def test_portal_root_pointer_passes_source_recheck
    @submission.pullLocation = RDF::URI.new('https://canonical.example.org')
    @submission.save
    @data['description'] = 'Root source'
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal 'Root source', fresh.description
  end

  def test_native_all_language_response_remains_syncable
    @data = Federation::FieldPolicy.with_all_languages do
      source_record = fresh
      source_record.bring(contact: [:name, :email])
      JSON.parse(LinkedData::Serializers::JSON.serialize(source_record,
        only: Federation::FieldPolicy::SYNC_FIELDS + [:submissionId, :pullLocation],
        params: {'display_links' => 'false', 'display_context' => 'false'}))
    end
    @client.data = @data
    result = sync
    assert result.success?, result.error_code.to_s
    assert_empty result.changed_fields
  end

  def test_private_visibility_is_an_atomic_commit_precondition
    @ontology.viewingRestriction = 'private'
    @ontology.save
    @client.visibility = 'private'
    @data['description'] = 'Restricted source metadata'
    job = service
    writer = job.method(:persist)
    ontology = @ontology
    changed = false
    job.define_singleton_method(:persist) do |record, **options|
      unless changed
        ontology.viewingRestriction = 'public'
        ontology.save
        changed = true
      end
      writer.call(record, **options)
    end
    result = job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    refute result.success?
    assert_equal 'Local description', fresh.description
    assert_nil fresh.metadataSyncedAt
  end

  def test_failed_old_worker_cannot_compensate_over_newer_success
    @data['description'] = 'Older worker'
    job = service
    writer = job.method(:persist)
    loader = method(:fresh)
    advanced = false
    job.define_singleton_method(:persist) do |record, **options|
      result = writer.call(record, **options)
      if options[:publish] && !advanced
        advanced = true
        newer = loader.call
        newer.description = 'Newer successful metadata'
        newer.metadataSyncedAt = DateTime.iso8601('2030-01-01T00:00:00Z')
        revision = newer.metadataSyncRevision
        newer.metadataSyncRevision = 'newer-revision'
        writer.call(newer, expected_revision: revision)
        raise IOError, 'older worker failed after newer publication'
      end
      result
    end
    result = job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    refute result.success?
    assert_equal 'Newer successful metadata', fresh.description
    assert_equal '2030-01-01T00:00:00+00:00', fresh.metadataSyncedAt.iso8601
  end

  def test_repeat_sync_updates_only_source_owned_agent_details
    @data['hasCreator'] = [{'@id' => 'https://canonical.example.org/agents/' + SecureRandom.hex(6),
      'name' => 'First source name', 'agentType' => 'person'}]
    result = sync
    assert result.success?, result.error_code.to_s
    id = fresh.hasCreator.first.id
    @created << LinkedData::Models::Agent.find(id).first
    @data['hasCreator'].first['name'] = 'Updated source name'
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal id, fresh.hasCreator.first.id
    assert_equal 'Updated source name', LinkedData::Models::Agent.find(id).include(:name).first.name
  end

  # Partner decisions on #850, 2 Dec 2026.
  def test_follows_latest_canonical_submission_whatever_its_number
    @data['submissionId'] = 8
    @data['description'] = 'Canonical latest description'
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal 3, fresh.submissionId
    assert_equal 'Canonical latest description', fresh.description
    assert_equal @source.submission_url(8), fresh.metadataSyncSource.to_s
  end

  def test_cleared_local_values_are_reported_for_canonical_curators
    @submission.abstract = 'Local abstract'
    @submission.save
    @data['abstract'] = nil
    result = sync
    assert result.success?, result.error_code.to_s
    assert_nil fresh.abstract
    assert_equal({abstract: 'Local abstract'}, result.cleared_fields)
    assert_equal 'abstract=Local abstract', result.cleared_log
  end

  def test_cleared_people_are_logged_by_name_and_email
    email = SecureRandom.hex(5) + '@example.org'
    local = LinkedData::Models::Agent.new(name: 'Local Publisher', agentType: 'organization', email: email, creator: @owner)
    local.save
    @created << local
    @submission.publisher = [local]
    @submission.save
    @data['publisher'] = []
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal "publisher=Local Publisher <#{email}>", result.cleared_log
  end

  def test_source_categories_map_to_local_categories_by_acronym
    acronym = 'FEDCAT' + SecureRandom.hex(3).upcase
    category = LinkedData::Models::Category.new(acronym: acronym, name: acronym)
    category.save
    @created << category
    # Real lang=ALL shape, with BiodivPortal's comma-joined value (DEV probe, 2 Dec 2026).
    @data['hasDomain'] = {'@none' => ["https://canonical.example.org/categories/#{acronym}, https://canonical.example.org/categories/NOTHERE",
      'Free text subject']}
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal [category.id.to_s, 'Free text subject'].sort, Array(fresh.hasDomain).map(&:to_s).sort
  end

  def test_portal_generated_addresses_are_local_or_cleared
    @data['openSearchDescription'] = 'http://192.168.56.10:8080/search?ontologies=A&q='
    @data['uriLookupEndpoint'] = nil
    result = sync
    assert result.success?, result.error_code.to_s
    stored = fresh
    stored.ontology.bring(:acronym)
    expected = LinkedData::Models::OntologySubmission.open_search_default(stored).to_s
    assert_equal expected, fresh.openSearchDescription.to_s
    refute_match(/192\.168/, fresh.openSearchDescription.to_s)
    assert_includes expected, "ontologies=#{@ontology.acronym}"
    assert_nil fresh.uriLookupEndpoint
  end

  def test_local_catalog_stays_next_to_the_canonical_ones
    canonical, local = 'https://canonical.example.org/', LinkedData.settings.rest_url_prefix
    [[[canonical], [canonical, local]], [[canonical, local], [canonical, local]], [[], [local]], [nil, [local]]].each do |sent, stored|
      @data['includedInDataCatalog'] = sent
      result = sync
      assert result.success?, result.error_code.to_s
      assert_equal stored.sort, fresh.includedInDataCatalog.map(&:to_s).sort
      assert_empty sync.changed_fields
    end
  end

  def test_unchanged_form_is_accepted_before_the_local_catalog_is_added
    @submission.includedInDataCatalog = [RDF::URI.new('https://canonical.example.org/')]
    params = {'includedInDataCatalog' => ['https://canonical.example.org/']}
    context = OpenStruct.new(managed?: true, source: @source)
    assert_empty Federation::EditPolicy.filter(@submission, params, context: context)
  end

  def test_language_tagged_agent_names_are_accepted
    # BiodivPortal ETS, 2 Dec 2026: names and types arrive language-tagged or as {"@none" => ...}.
    @data['publisher'] = [{'@id' => 'https://canonical.example.org/agents/' + SecureRandom.hex(6),
      'name' => {'en' => 'Tagged Publisher'}, 'agentType' => {'@none' => 'organization'}, 'email' => nil, 'identifiers' => []}]
    result = sync
    assert result.success?, result.error_code.to_s
    agent = LinkedData::Models::Agent.find(fresh.publisher.first.id).include(:name, :agentType).first
    @created << agent
    assert_equal 'Tagged Publisher', agent.name
    assert_equal 'organization', agent.agentType
  end

  def test_existing_local_agent_with_same_email_is_reused_unchanged
    email = SecureRandom.hex(5) + '@example.org'
    local = LinkedData::Models::Agent.new(name: 'Local name', agentType: 'person', email: email, creator: @owner)
    local.save
    @created << local
    @data['hasCreator'] = [{'@id' => 'https://canonical.example.org/agents/' + SecureRandom.hex(6),
      'name' => 'Source name', 'agentType' => 'person', 'email' => email}]
    result = sync
    assert result.success?, result.error_code.to_s
    assert_equal local.id, fresh.hasCreator.first.id
    assert_equal 'Local name', LinkedData::Models::Agent.find(local.id).include(:name).first.name
  end

  def test_chained_source_is_rejected_without_guessing_another_canonical_portal
    @data['pullLocation'] = 'https://other.example.org/ontologies/A/download'
    @data['description'] = 'Chained metadata'
    job = Federation::MetadataSync.new(source: @source, client: @client, lock: @lock,
      portals: [{name: 'Other', api: 'https://other-api.example.org', ui: 'https://other.example.org'}])
    result = job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    refute result.success?
    assert_equal :source_not_canonical, result.error_code
    assert_equal 'Local description', fresh.description
  end

  def test_source_owned_agent_update_is_rolled_back_with_failed_queue
    @data['hasCreator'] = [{'@id' => 'https://canonical.example.org/agents/' + SecureRandom.hex(6),
      'name' => 'Before failure', 'agentType' => 'person'}]
    assert sync.success?
    id = fresh.hasCreator.first.id
    @created << LinkedData::Models::Agent.find(id).first
    previous_time = fresh.metadataSyncedAt
    @data['hasCreator'].first['name'] = 'Must be rolled back'
    @data['prefLabelProperty'] = 'https://example.org/reprocess'
    job = Federation::MetadataSync.new(source: @source, client: @client, lock: @lock,
      queue: ->(_) { raise IOError, 'queue unavailable' })
    result = job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    refute result.success?
    assert_equal 'Before failure', LinkedData::Models::Agent.find(id).include(:name).first.name
    assert_equal previous_time, fresh.metadataSyncedAt
  end

  def test_replacement_worker_cannot_adopt_uncommitted_shared_agent
    assert_shared_agent_race(shared: true)
  end

  def test_unrelated_replacement_worker_waits_for_compensation
    assert_shared_agent_race(shared: false)
  end

  def assert_shared_agent_race(shared:)
    source_id = 'https://canonical.example.org/agents/' + SecureRandom.hex(6)
    @data['hasCreator'] = [{'@id' => source_id, 'name' => 'Original name', 'agentType' => 'person'}]
    assert sync.success?
    agent_id = fresh.hasCreator.first.id
    @created << LinkedData::Models::Agent.find(agent_id).first
    previous_time = fresh.metadataSyncedAt
    second = LinkedData::Models::OntologySubmission.new
    @submission.loaded_attributes.each { |field| second.public_send("#{field}=", @submission.public_send(field)) }
    second.submissionId = 4
    second.save
    @created << second
    @data['hasCreator'].first['name'] = 'Older worker name'
    newer_data = JSON.parse(JSON.generate(@data))
    newer_data['submissionId'] = 4
    newer_data['hasCreator'].first['name'] = 'Newer successful agent name'
    newer_data['hasCreator'] = [] unless shared
    lease = Object.new
    lease.define_singleton_method(:held?) { true }
    replacement_lock = Object.new
    replacement_lock.define_singleton_method(:synchronize) { |_, &block| block.call(lease) }
    newer_client = Client.new(newer_data)
    newer_job = Federation::MetadataSync.new(source: @source, client: newer_client, lock: replacement_lock)
    older_job = service
    writer = older_job.method(:persist)
    owner = @owner
    newer_result = nil
    advanced = false
    older_job.define_singleton_method(:persist) do |record, **options|
      value = writer.call(record, **options)
      if options[:publish] && !advanced
        advanced = true
        newer_result = newer_job.call(submission: second, actor: owner, correspondence: :same_id)
        raise IOError, 'older worker failed while replacement was waiting'
      end
      value
    end
    result = older_job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    refute result.success?
    assert_equal :sync_in_progress, newer_result.error_code
    assert_equal 0, newer_client.calls.to_i
    assert_equal 'Original name', LinkedData::Models::Agent.find(agent_id).include(:name).first.name
    assert_nil LinkedData::Models::OntologySubmission.find(second.id).include(:metadataSyncedAt).first.metadataSyncedAt
    assert_equal previous_time, fresh.metadataSyncedAt
  end

  def test_lost_finalization_response_does_not_undo_committed_metadata
    @data['description'] = 'Committed despite response loss'
    job = service
    writer = job.method(:persist)
    job.define_singleton_method(:persist) do |record, **options|
      value = writer.call(record, **options)
      raise IOError, 'lost final response' if options[:complete]
      value
    end
    result = job.call(submission: @submission, actor: @owner, correspondence: :same_id)
    assert result.success?, result.error_code.to_s
    assert_equal 'Committed despite response loss', fresh.description
    refute_nil fresh.metadataSyncedAt
    assert_nil Federation::WriteReservation.new.state.owner
  end

  def test_persistent_reservation_blocks_worker_after_redis_lease_expires
    reservation = Federation::WriteReservation.new
    token = SecureRandom.uuid
    assert reservation.claim(reservation.state.epoch, token)
    begin
      result = sync
      assert_equal :sync_in_progress, result.error_code
      assert_equal 0, @client.calls.to_i
      assert_equal 'Local description', fresh.description
      assert_nil fresh.metadataSyncedAt
    ensure
      reservation.release(token)
    end
  end

  def test_private_source_cannot_create_globally_readable_reference_records
    assert sync.success?
    stamp = fresh.metadataSyncedAt
    @ontology.viewingRestriction = 'private'
    @ontology.save
    @client.visibility = 'private'
    email = SecureRandom.hex(6) + '@example.org'
    @data['description'] = 'Must not publish with a private contact'
    @data['contact'] = [{'name' => 'Private source contact', 'email' => email}]
    result = sync
    refute result.success?
    assert_equal :source_visibility_conflict, result.error_code
    assert_nil LinkedData::Models::Contact.where(email: email).first
    assert_equal [@contact.id], fresh.contact.map(&:id)
    assert_equal 'Local description', fresh.description
    assert_equal stamp, fresh.metadataSyncedAt
    assert_equal 'private', fresh.ontology.bring(:viewingRestriction).viewingRestriction
    assert_empty @queued
  end

  def test_private_source_cannot_create_agents_or_nested_references
    assert sync.success?
    stamp = fresh.metadataSyncedAt
    @ontology.viewingRestriction = 'private'
    @ontology.save
    @client.visibility = 'private'
    name = 'Private agent ' + SecureRandom.hex(6)
    affiliation = 'Private affiliation ' + SecureRandom.hex(6)
    @data['hasCreator'] = [{'@id' => 'https://canonical.example.org/agents/' + SecureRandom.hex(6),
      'name' => name, 'agentType' => 'person',
      'affiliations' => [{'@id' => 'https://canonical.example.org/agents/' + SecureRandom.hex(6),
        'name' => affiliation, 'agentType' => 'organization'}]}]
    @data['description'] = 'Must not publish with a private agent'
    result = sync
    refute result.success?
    assert_equal :source_visibility_conflict, result.error_code
    assert_nil LinkedData::Models::Agent.where(name: name).first
    assert_nil LinkedData::Models::Agent.where(name: affiliation).first
    assert_empty fresh.hasCreator
    assert_equal 'Local description', fresh.description
    assert_equal stamp, fresh.metadataSyncedAt
    assert_equal 'private', fresh.ontology.bring(:viewingRestriction).viewingRestriction
    assert_empty @queued
  end

  def test_private_source_can_reuse_unchanged_agent_but_cannot_update_it
    @data['hasCreator'] = [{'@id' => 'https://canonical.example.org/agents/' + SecureRandom.hex(6),
      'name' => 'Existing public reference', 'agentType' => 'person'}]
    assert sync.success?
    id = fresh.hasCreator.first.id
    @created << LinkedData::Models::Agent.find(id).first
    @ontology.viewingRestriction = 'private'
    @ontology.save
    @client.visibility = 'private'
    @data['description'] = 'Allowed private root metadata'
    assert sync.success?
    stamp = fresh.metadataSyncedAt
    @data['description'] = 'Must not publish with a changed private agent'
    @data['hasCreator'].first['name'] = 'Must remain private'
    result = sync
    refute result.success?
    assert_equal :source_visibility_conflict, result.error_code
    assert_equal 'Existing public reference', LinkedData::Models::Agent.find(id).include(:name).first.name
    assert_equal [id], fresh.hasCreator.map(&:id)
    assert_equal 'Allowed private root metadata', fresh.description
    assert_equal stamp, fresh.metadataSyncedAt
    assert_equal 'private', fresh.ontology.bring(:viewingRestriction).viewingRestriction
    assert_empty @queued
  end
end
