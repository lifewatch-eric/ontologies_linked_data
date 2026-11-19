require_relative 'test_metadata_sync'

class TestFederationMetadataSync
  def test_crash_after_reservation_can_be_recovered_by_another_process
    assert_crash_recovery(:reserved)
  end

  def test_crash_after_creating_references_can_be_recovered_by_another_process
    assert_crash_recovery(:references)
  end

  def test_crash_after_rdf_publication_can_be_recovered_by_another_process
    assert_crash_recovery(:published)
  end

  def test_crash_after_final_commit_needs_no_recovery
    assert_crash_recovery(:complete)
  end

  def test_interrupted_recovery_can_be_resumed_by_another_process
    assert_crash_recovery(:published, interrupt_recovery: true)
  end

  def test_recovery_finishes_cache_cleanup_after_helper_rdf_deletion
    assert_crash_recovery(:references, interrupt_delete: true)
  end

  def test_recovery_retains_a_new_helper_adopted_by_another_resource
    assert_crash_recovery(:references, adopted: true)
  end

  def test_recovery_preserves_newer_submission_revision_and_keeps_reservation
    assert_crash_recovery(:published, conflict: :root)
  end

  def test_recovery_preserves_a_changed_shared_agent_and_keeps_reservation
    assert_crash_recovery(:published, conflict: :agent)
  end

  def assert_crash_recovery(cut, interrupt_recovery: false, interrupt_delete: false, conflict: nil, adopted: false)
    previous_cache = LinkedData.settings.enable_http_cache
    source_id = 'https://canonical.example.org/agents/' + SecureRandom.hex(6)
    @data['hasCreator'] = [{'@id' => source_id, 'name' => 'Before crash', 'agentType' => 'person'}]
    assert sync.success?
    agent_id = fresh.hasCreator.first.id
    @created << LinkedData::Models::Agent.find(agent_id).first
    before_time = fresh.metadataSyncedAt
    LinkedData.settings.enable_http_cache = true if interrupt_delete
    email = SecureRandom.hex(6) + '@example.org'
    @data['contact'] = [{'name' => 'Crash contact', 'email' => email}]
    @data['description'] = 'Interrupted metadata'
    @data['hasCreator'].first['name'] = 'Interrupted agent'
    worker = fork do
      job = service
      job.instance_variable_set(:@clock, -> { DateTime.iso8601('2030-01-01T00:00:00Z') })
      checks = 0
      checker = job.method(:ensure_current!)
      job.define_singleton_method(:ensure_current!) do |candidate, lease = nil|
        checker.call(candidate, lease)
        if lease.nil?
          checks += 1
          exit! 91 if (cut == :reserved && checks == 1) || (cut == :references && checks == 2)
        end
      end
      if cut == :published
        client = Goo.sparql_update_client
        update_writer = client.method(:update)
        client.define_singleton_method(:update) do |*args, **options|
          value = update_writer.call(*args, **options)
          exit! 91 if Federation::WriteReservation.new.state.published
          value
        end
      end
      writer = job.method(:persist)
      job.define_singleton_method(:persist) do |record, **options|
        value = writer.call(record, **options)
        exit! 91 if cut == :complete && options[:complete]
        value
      end
      job.call(submission: @submission, actor: @owner, correspondence: :same_id)
      exit! 92
    end
    assert_equal 91, Process.wait2(worker).last.exitstatus
    # A process death also leaves the Redis lease until expiry; emulate its expiry only in this fixture.
    @redis.del('federation:metadata-sync:write')
    reservation = Federation::WriteReservation.new
    token = reservation.state.owner
    if cut == :complete
      assert_nil token
      assert_nil reservation.journal(reservation.state.epoch)
      assert_equal 'Interrupted metadata', fresh.description
      refute_equal before_time, fresh.metadataSyncedAt
      @created << LinkedData::Models::Contact.where(email: email).first
      return
    end
    refute_nil token
    journal = reservation.journal(token)
    assert_equal @submission.id.to_s, journal.fetch('target')
    if adopted
      created_id = journal['created'].find { |item| item['model'] == 'Contact' }.fetch('id')
      adopted_graph = RDF::URI.new('urn:federation:recovery:test:' + SecureRandom.uuid).to_ntriples
      adoption = "<urn:federation:adopter> <urn:federation:contact> #{RDF::URI.new(created_id).to_ntriples} ."
      Goo.sparql_update_client.update("INSERT DATA { GRAPH #{adopted_graph} { #{adoption} } }")
    end
    assert_raises(ArgumentError) { Federation::RecoveryJournal.recover(token: token, actor: @owner) }
    assert_raises(ArgumentError) { Federation::RecoveryJournal.recover(token: token, actor: @owner, worker_stopped: true) }
    assert_equal token, reservation.state.owner
    @owner.role = [LinkedData::Models::Users::Role.find('ADMINISTRATOR').first]
    @owner.save
    assert_raises(Federation::RecoveryJournal::Conflict) do
      Federation::RecoveryJournal.recover(token: SecureRandom.uuid, actor: @owner, worker_stopped: true)
    end
    if conflict
      record = conflict == :root ? fresh : LinkedData::Models::Agent.find(agent_id).first
      field = conflict == :root ? :metadataSyncRevision : :name
      predicate = record.class.attribute_uri(field).to_ntriples
      graph, subject = record.graph.to_ntriples, record.id.to_ntriples
      Goo.sparql_update_client.update("DELETE { GRAPH #{graph} { #{subject} #{predicate} ?old } } INSERT { GRAPH #{graph} { #{subject} #{predicate} \"newer unrelated edit\" } } WHERE { GRAPH #{graph} { #{subject} #{predicate} ?old } }")
      assert_raises(Federation::RecoveryJournal::Conflict) do
        Federation::RecoveryJournal.recover(token: token, actor: @owner, worker_stopped: true)
      end
      assert_equal token, reservation.state.owner
      assert_equal 'Interrupted metadata', fresh.description
      if conflict == :agent
        assert_equal 'newer unrelated edit', LinkedData::Models::Agent.find(agent_id).include(:name).first.name
      end
      @created << LinkedData::Models::Contact.where(email: email).first
      return
    end
    if interrupt_recovery
      interrupted = fork do
        refresher = Federation::RecoveryJournal.instance_method(:refresh)
        Federation::RecoveryJournal.define_method(:refresh) do |record|
          refresher.bind(self).call(record)
          exit! 94
        end
        Federation::RecoveryJournal.recover(token: token, actor: @owner, worker_stopped: true)
        exit! 95
      end
      assert_equal 94, Process.wait2(interrupted).last.exitstatus
      @redis.del('federation:metadata-sync:write')
      assert_equal token, reservation.state.owner
      assert_nil reservation.state.published
    end
    if interrupt_delete
      interrupted = fork do
        LinkedData::Models::Contact.define_method(:delete) do |*|
          Goo::Base::Resource.instance_method(:delete).bind(self).call
          exit! 96
        end
        Federation::RecoveryJournal.recover(token: token, actor: @owner, worker_stopped: true)
        exit! 97
      end
      assert_equal 96, Process.wait2(interrupted).last.exitstatus
      @redis.del('federation:metadata-sync:write')
      assert_nil LinkedData::Models::Contact.where(email: email).first
      tombstone = LinkedData::Models::Contact.new
      tombstone.id = RDF::URI.new(journal['created'].find { |item| item['model'] == 'Contact' }.fetch('id'))
      refute_nil tombstone.cache_read
    end
    root = File.expand_path('../../..', __dir__)
    recovered = system({'FEDERATION_RECOVERY_HTTP_CACHE' => interrupt_delete ? '1' : '0'},
      RbConfig.ruby, '-I' + File.join(root, 'lib'), '-I' + File.join(root, 'test'), File.join(root, 'bin/federation_metadata_recover'),
      '--config', File.join(root, 'test/services/federation/recovery_config.rb'), '--user', @owner.username,
      '--token', token, '--confirm-writers-stopped', out: File::NULL, err: File::NULL)
    assert recovered, 'Recovery CLI must succeed in a fresh Ruby interpreter'
    assert_nil reservation.state.owner
    assert_nil reservation.journal(token)
    assert_nil tombstone.cache_read if tombstone
    assert_equal 'Local description', fresh.description
    assert_equal before_time, fresh.metadataSyncedAt
    assert_equal @source.submission_url(3), fresh.metadataSyncApprovedSource.to_s
    assert_equal 'Before crash', LinkedData::Models::Agent.find(agent_id).include(:name).first.name
    remaining = LinkedData::Models::Contact.where(email: email).first
    adopted ? refute_nil(remaining) : assert_nil(remaining)
    assert sync.success?, 'A recovered reservation must permit another synchronization'
    @created << LinkedData::Models::Contact.where(email: email).first
  ensure
    Goo.sparql_update_client.update("DELETE DATA { GRAPH #{adopted_graph} { #{adoption} } }") if adopted_graph
    @redis.del('federation:metadata-sync:write') if @redis
    reservation.release(token) if reservation && token && reservation.state.owner == token
    LinkedData.settings.enable_http_cache = previous_cache
  end
end
