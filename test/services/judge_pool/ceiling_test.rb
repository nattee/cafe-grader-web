require 'test_helper'

class JudgePoolCeilingTest < ActiveSupport::TestCase
  # 14 testcases, wall_limit_s 3.0, compile_wall_s 21, 2 MiB of files in all
  # (the checker and an initializer only when asked for).
  def env(initializer: nil, checker: false, wall: 3.0, n: 14)
    mib = 1_048_576
    files = { 'managers' => [], 'initializers' => [], 'data_files' => [] }
    files['checker'] = { 'name' => 'checker', 'sha256' => 'a' * 64, 'bytes' => 0 } if checker
    {
      'language' => { 'compile_wall_s' => 21 },
      'dataset' => {
        'wall_limit_s' => wall, 'initializer_filename' => initializer, 'files' => files,
        'testcases' => Array.new(n) { |i| { 'id' => i, 'input' => { 'bytes' => mib / n.to_f * 1 }, 'answer' => { 'bytes' => mib / n.to_f * 1 } } }
      }
    }
  end

  test('claim stage') { assert_in_delta 60 + 2 + 21 + 10 + 60, JudgePool::Ceiling.claim_s(env), 0.01 }
  test('claim stage with an initializer') { assert_in_delta 60 + 2 + 120 + 21 + 10 + 60, JudgePool::Ceiling.claim_s(env(initializer: 'init.rb')), 0.01 }
  test('run stage') { assert_in_delta 14 * (3.0 + 5) + 60, JudgePool::Ceiling.run_s(env), 0.01 }
  test('run stage with its own checker') { assert_in_delta 14 * (3.0 + 5 + 30) + 60, JudgePool::Ceiling.run_s(env(checker: true)), 0.01 }
  test('a 0.1 s limit (wall 1.2 s) and one testcase') do
    # isolate may take 1.2 s of wall; the ceiling adds 5 s of box setup and the 60 s stage margin
    assert_in_delta 1.2 + 5 + 60, JudgePool::Ceiling.run_s(env(wall: 1.2, n: 1)), 0.001
  end
  test('the wait stage is ten minutes') { assert_equal 600, JudgePool::Ceiling::WAIT_S }

  test 'a real stored envelope: every named file counts toward the claim stage' do
    sub, ds = poolable_submission
    e = JudgePool::EnvelopeStore.build(sub, ds, priority: 0)
    bytes = e['dataset']['testcases'].sum { |t| t['input']['bytes'] + t['answer']['bytes'] }
    assert_in_delta 60 + bytes / 1_048_576.0 + e['language']['compile_wall_s'] + 70, JudgePool::Ceiling.claim_s(e), 0.01
  end
end
