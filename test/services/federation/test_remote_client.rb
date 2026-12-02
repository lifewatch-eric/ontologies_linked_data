require_relative 'test_helper'
require 'json'
require 'ostruct'
require_relative '../../../lib/ontologies_linked_data/services/federation/remote_client'
require_relative '../../../lib/ontologies_linked_data/services/federation/source_resolver'

class TestFederationRemoteClient < FederationUnitTest
  Federation = LinkedData::Services::Federation
  Response = Struct.new(:code, :body, :content_type) do
    def [](name)
      content_type if name == 'Content-Type'
    end
    def read_body
      yield body
    end
  end
  class Session
    attr_accessor :use_ssl, :verify_mode, :open_timeout, :read_timeout
    attr_reader :request_value
    def initialize(response)
      @response = response
    end
    def request(req)
      @request_value = req
      yield @response
    end
  end

  def setup
    @source = Federation::SourceResolver.resolve(
      pull_location: 'https://ui.example.org/ontologies/STY/download?apikey=ignored',
      portals: [{name: 'Canonical', api: 'https://api.example.org', ui: 'https://ui.example.org'}],
      local_origin: 'https://local.example.org'
    )
  end

  def client(response, **options)
    @session = Session.new(response)
    Federation::RemoteClient.new(source: @source, api_key: 'read-key',
      http_factory: ->(_uri) { @session }, **options)
  end

  def test_fetch_uses_header_tls_and_explicit_field_selection
    remote = client(Response.new('200', '{"submissionId":3}', 'application/json'))
    assert_equal 3, remote.latest_submission['submissionId']
    assert_equal 'apikey token=read-key', @session.request_value['Authorization']
    assert_match(%r{\A/ontologies/STY/latest_submission\?}, @session.request_value.path)
    assert_match(/display=/, @session.request_value.path)
    assert_match(/lang=ALL/, @session.request_value.path)
    refute_match(/apikey|read-key/, @session.request_value.path)
    assert_equal true, @session.use_ssl
    assert_equal OpenSSL::SSL::VERIFY_PEER, @session.verify_mode
    refute_match(/read-key/, remote.inspect)
  end

  def test_redirect_is_never_followed
    remote = client(Response.new('302', 'secret', 'text/html'))
    error = assert_raises(Federation::RemoteClient::Failure) { remote.latest_submission }
    assert_equal :source_redirect_refused, error.error_code
    refute_match(/secret|read-key/, error.message)
  end

  def test_fetches_visibility_from_the_trusted_canonical_ontology
    remote = client(Response.new('200', '{"acronym":"STY","viewingRestriction":"public"}', 'application/json'))
    assert_equal 'public', remote.ontology['viewingRestriction']
    assert_match(%r{\A/ontologies/STY\?}, @session.request_value.path)
    assert_match(/viewingRestriction/, @session.request_value.path)
    refute_match(/lang=/, @session.request_value.path)
    refute_match(/apikey|read-key/, @session.request_value.path)
  end

  def test_authorization_and_missing_record_are_safe_codes
    {'401' => :source_unauthorized, '403' => :source_unauthorized, '404' => :source_submission_missing, '500' => :source_unavailable}.each do |status, code|
      remote = client(Response.new(status, 'remote private detail', 'application/json'))
      error = assert_raises(Federation::RemoteClient::Failure) { remote.latest_submission }
      assert_equal code, error.error_code
      refute_match(/private detail/, error.message)
    end
  end

  def test_rejects_non_json_and_malformed_json
    [Response.new('200', '<html>private</html>', 'text/html'), Response.new('200', '{', 'application/json')].each do |response|
      remote = client(response)
      assert_raises(Federation::RemoteClient::Failure) { remote.latest_submission }
    end
  end

  def test_limits_response_size
    remote = client(Response.new('200', '{"large":"123456789"}', 'application/json'), max_bytes: 8)
    error = assert_raises(Federation::RemoteClient::Failure) { remote.latest_submission }
    assert_equal :source_response_too_large, error.error_code
  end

  def test_refuses_missing_credential_before_request
    remote = Federation::RemoteClient.new(source: @source, api_key: nil,
      http_factory: ->(_uri) { flunk 'Must not request without credentials' })
    error = assert_raises(Federation::RemoteClient::Failure) { remote.latest_submission }
    assert_equal :missing_source_credential, error.error_code
  end

  def test_timeout_is_sanitized
    remote = Federation::RemoteClient.new(source: @source, api_key: 'read-key',
      http_factory: ->(_uri) { raise Timeout::Error, 'read-key' })
    error = assert_raises(Federation::RemoteClient::Failure) { remote.latest_submission }
    assert_equal :source_unavailable, error.error_code
    refute_match(/read-key/, error.message)
  end
end
