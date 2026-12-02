require_relative 'test_metadata_sync'

class TestFederationMetadataSync
  def unapprove
    @submission.metadataSyncApprovedSource = nil
    @submission.save
  end

  def preview
    service.preview(submission: @submission, actor: @owner)
  end

  def confirm(token, actor: @owner)
    service.confirm(submission: @submission, actor: actor, review_token: token)
  end

  def test_first_review_is_read_only_and_first_sync_needs_no_previous_success
    unapprove
    review = preview
    assert_nil review[:error_code]
    assert_equal :review, review[:state]
    assert_equal 3, review[:source][:submission_id]
    assert_nil fresh.metadataSyncApprovedSource
    assert_nil fresh.metadataSyncedAt
    assert_equal 'Local description', fresh.description
    assert_empty @queued
    @data['description'] = 'First canonical metadata'
    result = confirm(review.fetch(:review_token))
    assert_nil result.error_code
    assert_equal @source.ontology_url, fresh.metadataSyncApprovedSource.to_s
    assert_nil fresh.metadataSyncedAt
    result = service.call(submission: @submission, actor: @owner)
    assert result.success?, result.error_code.to_s
    assert_equal 'First canonical metadata', fresh.description
    refute_nil fresh.metadataSyncedAt
  end

  def test_failed_first_sync_keeps_approval_and_can_retry
    unapprove
    assert_nil confirm(preview.fetch(:review_token)).error_code
    @client.failure = RuntimeError.new('private source details')
    result = service.call(submission: @submission, actor: @owner)
    refute result.success?
    assert_equal @source.ontology_url, fresh.metadataSyncApprovedSource.to_s
    assert_nil fresh.metadataSyncedAt
    assert_equal 'Local description', fresh.description
    @client.failure = nil
    assert service.call(submission: @submission, actor: @owner).success?
  end

  def test_review_nonce_is_actor_bound_single_use_and_expires
    unapprove
    token = preview.fetch(:review_token)
    assert_equal :review_expired, confirm(token, actor: actor).error_code
    assert_nil fresh.metadataSyncApprovedSource
    assert_nil confirm(token).error_code
    assert_equal :review_expired, confirm(token).error_code
    unapprove
    token = preview.fetch(:review_token)
    @redis.del(Federation::Correspondence.key(token))
    assert_equal :review_expired, confirm(token).error_code
    assert_nil fresh.metadataSyncApprovedSource
  end

  def test_stale_review_cannot_confirm_a_changed_source
    unapprove
    token = preview.fetch(:review_token)
    @submission.pullLocation = RDF::URI.new('https://files.example.org/other.owl')
    @submission.save
    refute_nil confirm(token).error_code
    assert_nil fresh.metadataSyncApprovedSource
    assert_nil fresh.metadataSyncedAt
  end

  def test_unreviewed_nightly_or_explicit_same_id_cannot_bypass_approval
    unapprove
    @submission.metadataSyncedAt = DateTime.iso8601('2024-01-01T00:00:00Z')
    @submission.metadataSyncSource = RDF::URI.new(@source.submission_url(3))
    @submission.save
    result = service.call(submission: @submission, actor: @owner, correspondence: :same_id)
    assert_equal :submission_correspondence_required, result.error_code
    assert_equal 'Local description', fresh.description
    assert_nil fresh.metadataSyncApprovedSource
  end

  def test_invalid_review_does_not_write_failure_provenance
    unapprove
    @data.delete('description')
    result = preview
    assert_equal :incomplete_source_metadata, result[:error_code]
    assert_nil result[:review_token]
    assert_nil fresh.metadataSyncError
    assert_nil fresh.metadataSyncedAt
  end

  def test_context_confirmation_and_later_nightly_run_share_persisted_binding
    unapprove
    context = Federation::Context.new(fresh,
      portals: [{name: 'Canonical', api: @source.api_base, ui: @source.ui_base, apikey: 'fixture-key'}],
      local_origins: ['https://local.example.org'])
    job = service
    context.define_singleton_method(:service) { |**_| job }
    assert_equal :submission_correspondence_required, context.run(actor: @owner).error_code
    assert_equal 0, @client.calls.to_i
    token = context.preview(actor: @owner).fetch(:review_token)
    result = context.run(actor: @owner, review_token: token)
    assert result.success?, result.error_code.to_s
    assert context.run(actor: @owner).success?, 'Nightly execution must use approval without a review token'
    changed = fresh
    changed.submissionId = 4
    # Bound to the canonical ontology; the API resets the approval when a local number is edited.
    assert Federation::Correspondence.approved?(changed, @source)
    changed.submissionId = 3
    changed.pullLocation = RDF::URI.new(@submission.pullLocation.to_s + '?apikey=old-fixture')
    assert Federation::Correspondence.approved?(changed, @source)
  end

  def test_preview_nonce_is_invalidated_by_a_changed_local_revision
    unapprove
    token = preview.fetch(:review_token)
    @submission.metadataSyncRevision = SecureRandom.uuid
    @submission.save
    assert_equal :review_expired, confirm(token).error_code
    assert_nil fresh.metadataSyncApprovedSource
  end

  def test_confirmation_is_blocked_by_an_active_write_reservation
    unapprove
    token = preview.fetch(:review_token)
    reservation = Federation::WriteReservation.new
    owner = SecureRandom.uuid
    assert reservation.claim(reservation.state.epoch, owner)
    assert_equal :sync_in_progress, confirm(token).error_code
    assert_nil fresh.metadataSyncApprovedSource
  ensure
    reservation.release(owner) if reservation && owner
  end

  # DEV 2026-11-30: ETS/1 has notes/example values; BCO/1 also has notes/alternative.
  def test_first_sync_accepts_local_list_values
    @submission.notes = ['Local note']
    @submission.alternative = ['Local alternative']
    @submission.example = ['https://example.org/example']
    @submission.save
    unapprove
    result = confirm(preview.fetch(:review_token))
    assert_nil result.error_code
    assert_equal @source.ontology_url, fresh.metadataSyncApprovedSource.to_s
    @data['description'] = 'Canonical description'
    result = service.call(submission: @submission, actor: @owner)
    assert result.success?, result.error_code.to_s
    assert_equal 'Canonical description', fresh.description
  end

  # Shape of real lang=ALL responses (BiodivPortal BCO/1, AgroPortal STY/2), recorded on DEV 2026-11-30.
  def test_sync_of_all_language_payload_round_trips_and_is_stable
    @submission.notes = ['Local note']
    @submission.save
    @data.merge!('description' => {'@none' => 'Canonical description'}, 'status' => {'@none' => 'production'},
      'notes' => {'@none' => ['Canonical note']}, 'alternative' => {'@none' => ['Canonical alternative']},
      'homepage' => {'@none' => 'https://example.org/home'}, 'hasLicense' => {'@none' => 'https://example.org/license'},
      'publication' => {'@none' => ['https://example.org/pub']})
    unapprove
    assert_nil confirm(preview.fetch(:review_token)).error_code
    result = service.call(submission: @submission, actor: @owner)
    assert result.success?, result.error_code.to_s
    plain = LinkedData::Models::OntologySubmission.find(@submission.id).include(LinkedData::Models::OntologySubmission.attributes).first
    assert_equal 'Canonical description', plain.description
    assert_equal ['Canonical note'], plain.notes
    assert_equal ['Canonical alternative'], plain.alternative
    assert_equal ['https://example.org/pub'], plain.publication.map(&:to_s)
    triples = lambda do |field, filter|
      predicate = LinkedData::Models::OntologySubmission.attribute_uri(field).to_ntriples
      query = "SELECT (COUNT(*) AS ?n) WHERE { GRAPH #{@submission.graph.to_ntriples} " \
              "{ #{@submission.id.to_ntriples} #{predicate} ?o #{filter} } }"
      Goo.sparql_query_client.query(query).first[:n].to_i
    end
    assert_equal 1, triples.call(:notes, '')
    assert_equal 1, triples.call(:homepage, 'FILTER(isIRI(?o))')
    assert_equal 1, triples.call(:hasLicense, 'FILTER(isIRI(?o))')
    assert_equal 1, triples.call(:publication, 'FILTER(isIRI(?o))')
    again = service.call(submission: @submission, actor: @owner)
    assert again.success?, again.error_code.to_s
    assert_empty again.changed_fields
    assert_empty @queued
  end

  # DEV 2026-11-30: deployed portals enable sparql-client's Redis query cache, whose update
  # requires a single-graph query object and raised NoMethodError on the raw federation updates.
  def test_first_sync_with_the_query_cache_enabled
    clients = [Goo.sparql_update_client, Goo.sparql_query_client].uniq
    previous = clients.map { |client| client.cache.redis_cache }
    clients.each { |client| client.cache.redis_cache = @redis }
    http_cache = LinkedData.settings.enable_http_cache
    LinkedData.settings.enable_http_cache = true # also on in deployed portals
    unapprove
    assert_nil confirm(preview.fetch(:review_token)).error_code
    @data['description'] = 'Cached canonical description'
    result = service.call(submission: @submission, actor: @owner)
    assert result.success?, result.error_code.to_s
    assert_equal 'Cached canonical description', fresh.description
  ensure
    clients&.zip(previous || [])&.each { |client, cache| client.cache.redis_cache = cache }
    LinkedData.settings.enable_http_cache = http_cache unless http_cache.nil?
  end

  # DEV 2026-11-30: BCO/1 holds a legacy plain-literal URI next to its RDF::URI value.
  def test_first_sync_accepts_a_legacy_literal_uri_value
    predicate = LinkedData::Models::OntologySubmission.attribute_uri(:URI).to_ntriples
    Goo.sparql_update_client.update("INSERT DATA { GRAPH #{@submission.graph.to_ntriples} " \
      "{ #{@submission.id.to_ntriples} #{predicate} \"https://legacy.example.org/submissions/3\" } }")
    unapprove
    result = confirm(preview.fetch(:review_token))
    assert_nil result.error_code
    result = service.call(submission: @submission, actor: @owner)
    assert result.success?, result.error_code.to_s
  end

  def test_review_nonce_cannot_be_used_for_another_local_resource
    unapprove
    token = preview.fetch(:review_token)
    other = Struct.new(:id, :pullLocation, :submissionId, :metadataSyncRevision).new(
      RDF::URI.new('https://local.example.org/ontologies/OTHER/submissions/3'),
      @submission.pullLocation, 3, @submission.metadataSyncRevision)
    refute Federation::Correspondence.new(@source, @redis).consume(other, @owner, token)
    assert_nil fresh.metadataSyncApprovedSource
    assert_nil confirm(token).error_code
  end
end
