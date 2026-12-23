# frozen_string_literal: true

require "test_helper"

class TestHelperTest < Minitest::Test
  # minitest-reporters needs minitest, which Bundler puts in front. If fast_rspec came later, the suite would be as
  # green on one core, and nobody would notice.
  def test_the_suite_runs_on_fast_rspec_where_it_is_installed
    skip "fast_rspec is not installed" unless Gem.loaded_specs.key?("fast_rspec")

    assert_includes Minitest.method(:run).source_location.first, Gem.loaded_specs["fast_rspec"].full_gem_path
  end
end
