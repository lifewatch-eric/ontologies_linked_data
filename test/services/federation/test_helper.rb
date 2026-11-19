require 'minitest/autorun'

# The library's standalone bundle uses Minitest 4; API consumers use Minitest 5.
class FederationUnitTest < (defined?(Minitest::Test) ? Minitest::Test : MiniTest::Unit::TestCase)
end
