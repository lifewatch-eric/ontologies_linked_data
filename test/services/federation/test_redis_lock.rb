require_relative 'integration_helper'
require_relative '../../../lib/ontologies_linked_data/services/federation/redis_lock'

class TestFederationRedisLock < FederationIntegrationTest
  def setup
    super
    @redis = Redis.new(host: 'federation-850-redis-ut', port: 6379)
    @key = 'federation:test:' + SecureRandom.hex(8)
    @lock = LinkedData::Services::Federation::RedisLock.new(redis: @redis)
  end

  def teardown
    @redis.del(@key) if @redis && @key
    super
  end

  def test_shared_lock_rejects_overlap_and_releases
    called = false
    @lock.synchronize(@key) do
      called = true
      assert_raises(LinkedData::Services::Federation::RedisLock::Busy) { @lock.synchronize(@key) { flunk 'Overlapping sync' } }
    end
    assert called
    assert_nil @redis.get(@key)
  end

  def test_exception_releases_only_own_token
    assert_raises(RuntimeError) { @lock.synchronize(@key) { raise 'failure' } }
    assert_nil @redis.get(@key)
    @lock.synchronize(@key) { @redis.set(@key, 'new-owner') }
    assert_equal 'new-owner', @redis.get(@key)
  end

  def test_lost_lock_is_detected_before_commit
    @lock.synchronize(@key) do |lease|
      @redis.del(@key)
      refute lease.held?
    end
  end
end
