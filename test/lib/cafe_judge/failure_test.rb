require 'test_helper'

class CafeJudgeFailureTest < ActiveSupport::TestCase
  test 'every class of the spec has a domain' do
    assert_equal 11, CafeJudge::Failure::CLASSES.size
    assert CafeJudge::Failure::CLASSES.all? { |c| CafeJudge::Failure.domain(c) }
    assert_equal :dataset, CafeJudge::Failure.domain('file_gone')
    assert_equal :capability, CafeJudge::Failure.domain(:net_gate_missing)
    assert_nil CafeJudge::Failure.domain('nope')
  end

  test 'the phases and the domain table' do
    assert_equal %w[fetch init compile run check], CafeJudge::Failure::PHASES
    assert_equal %i[job dataset worker capability server], CafeJudge::Failure::DOMAINS.keys
    assert_equal :server, CafeJudge::Failure.domain('fetch_failed')
    assert_equal :worker, CafeJudge::Failure.domain('disk_full')
  end
end
