require_relative 'test_helper'
require 'ontologies_linked_data'
require 'active_support/core_ext/object/blank'

class FederationIntegrationTest < FederationUnitTest
  def setup
    @sync_setting = LinkedData.settings.enable_metadata_sync if defined?(LinkedData.settings)
    skip 'Set FEDERATION_INTEGRATION=1 for disposable local model services' unless ENV['FEDERATION_INTEGRATION'] == '1'
    unless self.class.class_variable_defined?(:@@federation_configured)
      LinkedData.config do |c|
        c.goo_backend_name = 'virtuoso'
        c.goo_host = 'federation-850-virtuoso-ut'
        c.goo_port = 8890
        c.goo_path_query = '/sparql'
        c.goo_path_data = '/sparql-graph-crud'
        c.goo_path_update = '/sparql'
        c.goo_redis_host = 'federation-850-redis-ut'
        c.http_redis_host = 'federation-850-redis-ut'
        c.search_server_url = 'http://federation-850-solr-ut:8983/solr'
        c.property_search_server_url = 'http://federation-850-solr-ut:8983/solr'
        c.enable_notifications = false
        c.enable_security = false
        c.main_languages = ['en']
      end
      Goo.use_cache = false
      LinkedData::Models::Users::Role.init_enum
      self.class.class_variable_set(:@@federation_configured, true)
    end
    LinkedData.settings.enable_metadata_sync = true
    @created = []
    source = LinkedData::Services::Federation::SourceResolver.resolve(
      pull_location: 'https://canonical.example.org/ontologies/A/download',
      portals: [{name: 'Canonical', api: 'https://canonical.example.org', ui: 'https://canonical.example.org'}],
      local_origin: 'https://local.example.org'
    )
    @source = source
  end

  def teardown
    return unless ENV['FEDERATION_INTEGRATION'] == '1'
    @mapper.rollback! if @mapper.respond_to?(:rollback!)
    # These fixtures contain metadata only, with no indexed classes or repository files.
    (@created || []).reverse_each do |record|
      LinkedData::Models::Base.instance_method(:delete).bind(record).call if record.persistent?
    end
  ensure
    LinkedData.settings.enable_metadata_sync = @sync_setting if defined?(@sync_setting)
  end

  def actor
    name = 'federation_' + SecureRandom.hex(6)
    user = LinkedData::Models::User.new(username: name, email: name + '@example.org', password: 'local-test-password')
    user.save
    @created << user
    user
  end
end
