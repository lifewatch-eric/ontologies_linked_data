require_relative 'integration_helper'

# CLI acceptance uses only the disposable integration backend, never application configuration.
raise 'Disposable integration configuration required' unless ENV['FEDERATION_INTEGRATION'] == '1'
FederationIntegrationTest.new('recovery_bootstrap').setup
LinkedData.settings.enable_http_cache = ENV['FEDERATION_RECOVERY_HTTP_CACHE'] == '1'
