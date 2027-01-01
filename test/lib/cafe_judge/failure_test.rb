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

  # spec 6.7 / 9.9: every class and its fault domain, whole
  test 'each class maps to the domain of the spec' do
    expected = {
      'agent_exception' => :job, 'isolate_failed' => :job, 'timeout' => :job,
      'initializer_failed' => :dataset, 'file_gone' => :dataset, 'hash_mismatch' => :dataset, 'bad_envelope' => :dataset,
      'missing_compiler' => :worker, 'disk_full' => :worker,
      'net_gate_missing' => :capability,
      'fetch_failed' => :server
    }
    assert_equal expected, CafeJudge::Failure::CLASSES.to_h { |c| [c, CafeJudge::Failure.domain(c)] }
  end
end
