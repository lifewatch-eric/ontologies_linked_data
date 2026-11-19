require_relative 'integration_helper'
require_relative '../../../lib/ontologies_linked_data/services/federation/context'

class TestFederationWriteReservation < FederationIntegrationTest
  Federation = LinkedData::Services::Federation

  def test_epoch_compare_and_swap_and_owner_only_release
    reservation = Federation::WriteReservation.new
    epoch = reservation.state.epoch
    token = SecureRandom.uuid
    assert reservation.claim(epoch, token)
    begin
      refute reservation.claim(epoch, SecureRandom.uuid)
      reservation.release('not-the-owner')
      assert_equal token, reservation.state.owner
      assert_nil reservation.state.published
      assert reservation.release(token)
      assert_nil reservation.state.owner
      refute reservation.claim(epoch, SecureRandom.uuid)
    ensure
      reservation.release(token)
    end
  end
end
