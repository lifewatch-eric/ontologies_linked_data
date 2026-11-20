require_relative 'test_helper'
require_relative '../../../lib/ontologies_linked_data/services/federation/source_resolver'

class TestFederationSourceResolver < FederationUnitTest
  Resolver = LinkedData::Services::Federation::SourceResolver

  def setup
    @portals = [{ name: 'Canonical', api: 'https://api.example.org/', ui: 'https://portal.example.org/', apikey: 'never-public' }]
  end

  def resolve(url, **options)
    Resolver.resolve(pull_location: url, portals: @portals, local_origin: 'https://local.example.org', **options)
  end

  def test_download_pointer_selects_source_and_discards_credentials
    source = resolve('https://portal.example.org/ontologies/OTHER/download?apikey=secret#fragment')
    assert source.consumer?
    assert_equal 'OTHER', source.acronym
    assert_equal 'https://api.example.org/ontologies/OTHER/submissions/7', source.submission_url(7)
    assert_equal 'https://portal.example.org/ontologies/OTHER', source.ui_url
    refute_match(/secret|never-public|apikey/, source.inspect)
  end

  def test_numbered_pointer_records_explicit_source_id
    assert_equal 4, resolve('https://api.example.org/ontologies/A/submissions/4/download').submission_id
  end

  def test_portal_root_uses_validated_local_acronym
    source = resolve('https://portal.example.org/', acronym: 'STY')
    assert source.consumer?
    assert_equal 'STY', source.acronym
  end

  def test_http_pointer_matches_https_portal_but_requests_stay_https
    source = resolve('http://portal.example.org/ontologies/A/download')
    assert source.consumer?
    assert_equal 'https://api.example.org/ontologies/A/submissions/3', source.submission_url(3)
    assert_equal 'https://portal.example.org/ontologies/A', source.ui_url
    assert_equal :local, resolve('http://local.example.org/ontologies/A/download').state
    refute resolve('http://portal.example.org:8080/ontologies/A/download').consumer?
  end

  def test_self_reference_is_local
    assert_equal :local, resolve('https://local.example.org/ontologies/A/download').state
  end

  def test_external_pointer_disables_sync
    assert_equal :disabled, resolve('https://files.example.org/A.owl').state
  end

  def test_invalid_urls_fall_back_to_local
    [nil, '', 'not a URL', 'file:///etc/passwd', 'https://user:password@portal.example.org/ontologies/A/download'].each do |url|
      assert_equal :local, resolve(url).state
    end
  end

  def test_deceptive_host_and_ports_are_not_trusted
    ['https://portal.example.org.evil.test/ontologies/A/download', 'https://portal.example.org:8443/ontologies/A/download'].each do |url|
      refute resolve(url).consumer?
    end
  end

  def test_malformed_known_portal_path_does_not_enable_local_curation
    ['/ontologies/../admin/download', '/ontologies/A%2fB/download', '/admin'].each do |path|
      source = resolve('https://portal.example.org' + path)
      assert source.managed?
      refute source.consumer?
    end
  end

  def test_configured_base_path_is_respected
    @portals = [{ 'name' => 'Canonical', 'api' => 'https://api.example.org/v1/', 'ui' => 'https://portal.example.org/resources/' }]
    source = resolve('https://api.example.org/v1/ontologies/A/download')
    assert_equal 'https://api.example.org/v1/ontologies/A/submissions/2', source.submission_url(2)
    assert_equal 'https://portal.example.org/resources/ontologies/A', source.ui_url
  end

  def test_non_tls_api_configuration_is_unavailable
    @portals[0][:api] = 'http://api.example.org/'
    source = resolve('https://portal.example.org/ontologies/A/download')
    assert source.managed?
    assert_equal :unavailable, source.state
  end

  def test_source_submission_url_rejects_invalid_ids
    source = resolve('https://portal.example.org/ontologies/A/download')
    [nil, 0, -1, '1/../../users', '1?apikey=key'].each do |id|
      assert_raises(ArgumentError) { source.submission_url(id) }
    end
  end
end
