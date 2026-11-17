require 'redis'
require 'securerandom'

module LinkedData
  module Services
    module Federation
      class RedisLock
        class Busy < StandardError; end
        RELEASE = "if redis.call('get', KEYS[1]) == ARGV[1] then return redis.call('del', KEYS[1]) else return 0 end".freeze
        Lease = Struct.new(:redis, :key, :token) do
          def held?
            redis.get(key) == token
          end
        end

        def initialize(redis:, ttl: 300)
          raise ArgumentError, 'Invalid sync lock duration' unless ttl.is_a?(Integer) && ttl.positive?
          @redis = redis
          @ttl = ttl
        end

        def synchronize(key)
          token = SecureRandom.hex(24)
          raise Busy, 'sync_in_progress' unless @redis.set(key, token, nx: true, ex: @ttl)
          begin
            yield Lease.new(@redis, key, token)
          ensure
            begin
              @redis.eval(RELEASE, keys: [key], argv: [token])
            rescue Redis::BaseError
              # The owned lease still expires if Redis is unavailable during release.
            end
          end
        end
      end
    end
  end
end
