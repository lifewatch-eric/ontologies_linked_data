require 'json'
require 'digest'
require 'securerandom'
require_relative 'source_resolver'

module LinkedData
  module Services
    module Federation
      class Correspondence
        CONSUME = "if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('del', KEYS[1]) else return 0 end".freeze

        def self.expected_uri(record, source)
          return unless source.consumer?
          return if source.submission_id && source.submission_id != record.submissionId
          parsed = SourceResolver.resolve(pull_location: record.pullLocation,
            portals: [{name: source.portal, api: source.api_base, ui: source.ui_base}],
            local_origin: [], acronym: source.acronym)
          return unless parsed.consumer? && parsed.acronym == source.acronym && parsed.submission_id == source.submission_id
          source.submission_url(record.submissionId)
        end

        def self.approved?(record, source)
          expected = expected_uri(record, source)
          expected && record.metadataSyncApprovedSource.to_s == expected
        end

        def self.key(token)
          'federation:metadata-sync:review:' + Digest::SHA256.hexdigest(token.to_s)
        end

        def initialize(source, redis)
          @source, @redis = source, redis
        end

        def issue(record, actor)
          token = SecureRandom.hex(32)
          @redis.set(self.class.key(token), payload(record, actor), ex: 600, nx: true)
          token
        end

        def consume(record, actor, token)
          return false unless token.is_a?(String) && token.match?(/\A[0-9a-f]{64}\z/)
          @redis.eval(CONSUME, keys: [self.class.key(token)], argv: [payload(record, actor)]) == 1
        end

        private

        def payload(record, actor)
          expected = self.class.expected_uri(record, @source)
          raise ArgumentError, 'Invalid source correspondence' unless expected && actor&.id
          JSON.generate(local: record.id.to_s, source: expected, actor: actor.id.to_s,
            revision: record.metadataSyncRevision.to_s)
        end
      end
    end
  end
end
