require 'test_helper'

class CafeJudgeEnvelopeTest < ActiveSupport::TestCase
  def sample(testcases: nil)
    {
      'protocol' => 1,
      'job' => { 'kind' => 'grade', 'shadow' => false, 'requires' => ['lang:cpp'] },
      'submission' => { 'id' => 11, 'language' => 'cpp',
                        'source' => { 'inline' => "int main(){}\n", 'filename' => 'main.cpp' } },
      'language' => { 'name' => 'cpp', 'pretty_name' => 'C++', 'exec_filename' => 'a.out', 'need_cg' => false, 'process_limit' => 1, 'compile_process_limit' => 64,
                      'isolate_options' => [], 'input_redirect' => true, 'compile_timeout_s' => 10, 'compile_wall_s' => 21 },
      'dataset' => { 'id' => 5, 'problem_id' => 7, 'problem_name' => 'demo', 'time_limit' => 1.0,
                     'cpu_kill_s' => 1.2, 'wall_limit_s' => 3.0, 'memory_limit' => 256,
                     'network_access' => false, 'evaluation_type' => 'default', 'score_type' => 'sum',
                     'compilation_type' => 'self_contained', 'main_filename' => nil,
                     'initializer_filename' => nil,
                     'testcases' => testcases || [{ 'id' => 1, 'num' => 1, 'code_name' => 'a', 'group' => 1, 'weight' => 10 }] }
    }
  end

  test 'readers expose every field' do
    e = CafeJudge::Envelope.new(sample)
    assert_equal 11, e.submission.id
    assert_equal 'cpp', e.submission.language
    assert_equal 'main.cpp', e.submission.source_filename
    assert_equal "int main(){}\n", e.submission.source_bytes
    assert_equal 'C++', e.language.pretty_name
    assert_equal 'a.out', e.language.exec_filename
    assert_equal false, e.language.need_cg
    assert_equal 1, e.language.process_limit
    assert_equal 64, e.language.compile_process_limit
    assert_equal 21, e.language.compile_wall_s
    d = e.dataset
    assert_equal [5, 7, 'demo', 1.0, 1.2, 3.0, 256], [d.id, d.problem_id, d.problem_name, d.time_limit, d.cpu_kill_s, d.wall_limit_s, d.memory_limit]
    assert_equal 'default', d.evaluation_type
    assert_equal 'sum', d.score_type
    assert_equal false, d.network_access
    refute d.with_managers?
    assert_equal ['lang:cpp'], e.requires
    assert_equal 'a', d.testcases.first.code_name
    assert_equal sample, e.to_h
  end

  test 'with_managers? follows compilation_type' do
    h = sample
    h['dataset']['compilation_type'] = 'with_managers'
    assert CafeJudge::Envelope.new(h).dataset.with_managers?
  end

  test 'dir_name is the code name unless it is nil or blank, as Testcase#get_name_for_dir' do
    codes = ['a b', '', '  ', nil, ' ', "\u3000", " \u00a0\t", "x\u3000"]
    tcs = codes.each_with_index.map { |c, i| { 'id' => i, 'num' => i + 1, 'code_name' => c, 'group' => 1, 'weight' => 1 } }
    names = CafeJudge::Envelope.new(sample(testcases: tcs)).dataset.testcases.map(&:dir_name)
    assert_equal ['a b', '2', '3', '4', '5', '6', '7', "x\u3000"], names
    legacy = codes.each_with_index.map { |c, i| Testcase.new(code_name: c, num: i + 1).get_name_for_dir }
    assert_equal legacy, names
  end

  test 'a base64 source comes back byte-identical' do
    h = sample
    h['submission']['source'] = { 'inline' => Base64.strict_encode64("a\xFF\xFE".b), 'encoding' => 'base64', 'filename' => 'x' }
    assert_equal "a\xFF\xFE".b, CafeJudge::Envelope.new(h).submission.source_bytes
  end

  def both_validators
    require 'json-schema'
    [true, false].each do |gem|
      CafeJudge::Envelope.stub(:gem_available?, gem) { yield gem }
    end
  end

  def invalid?(hash, **opts)
    CafeJudge::Envelope.validate!(hash, **opts)
    false
  rescue CafeJudge::Envelope::Invalid
    true
  end

  test 'both validators accept a valid envelope, symbol keys too' do
    both_validators do |gem|
      assert CafeJudge::Envelope.validate!(sample), "gem=#{gem}"
      sym = JSON.parse(JSON.generate(sample), symbolize_names: true)
      assert CafeJudge::Envelope.validate!(sym), "symbols, gem=#{gem}"
      assert_equal 5, CafeJudge::Envelope.new(sym).dataset.id
    end
  end

  test 'both validators reject each broken envelope' do
    cases = {
      'missing time_limit' => ->(h) { h['dataset'].delete('time_limit') },
      'unknown evaluation_type' => ->(h) { h['dataset']['evaluation_type'] = 'nonsense' },
      'source with neither inline nor sha256' => ->(h) { h['submission']['source'] = { 'filename' => 'x' } },
      'memory_limit 0' => ->(h) { h['dataset']['memory_limit'] = 0 },
      'time_limit 0' => ->(h) { h['dataset']['time_limit'] = 0 },
      'cpu_kill_s 0' => ->(h) { h['dataset']['cpu_kill_s'] = 0 },
      'wall_limit_s 0' => ->(h) { h['dataset']['wall_limit_s'] = 0 },
      'no process_limit' => ->(h) { h['language'].delete('process_limit') },
      'no compile_process_limit' => ->(h) { h['language'].delete('compile_process_limit') },
      'compile_process_limit 0' => ->(h) { h['language']['compile_process_limit'] = 0 },
      'compile_process_limit as text' => ->(h) { h['language']['compile_process_limit'] = '64' },
      'process_limit 0' => ->(h) { h['language']['process_limit'] = 0 },
      'process_limit as text' => ->(h) { h['language']['process_limit'] = '64' },
      'process_limit 2.5' => ->(h) { h['language']['process_limit'] = 2.5 }
    }
    both_validators do |gem|
      cases.each do |name, change|
        h = sample
        change.call(h)
        assert invalid?(h), "#{name} accepted, gem=#{gem}"
      end
      assert invalid?(sample, files: true), "no file sections accepted, gem=#{gem}"
      err = assert_raises(CafeJudge::Envelope::Invalid) { h = sample; h['dataset'].delete('time_limit'); CafeJudge::Envelope.validate!(h) }
      assert_match(/time_limit/, err.message)
    end
  end

  test 'the files variant needs file sections' do
    h = sample
    h['dataset']['files'] = { 'managers' => [], 'initializers' => [], 'data_files' => [] }
    h['dataset']['testcases'][0]['input'] = { 'sha256' => 'c' * 64, 'bytes' => 1 }
    h['dataset']['testcases'][0]['answer'] = { 'sha256' => 'd' * 64, 'bytes' => 1 }
    [true, false].each do |gem|
      CafeJudge::Envelope.stub(:gem_available?, gem) { assert CafeJudge::Envelope.validate!(h, files: true) }
    end
  end

  test 'isolate_options reads as one string, the list as a list' do
    h = sample
    h['language']['isolate_options'] = ['-d', '/etc', '--dir=/tmp:tmp']
    l = CafeJudge::Envelope.new(h).language
    assert_equal '-d /etc --dir=/tmp:tmp', l.isolate_options
    assert_equal ['-d', '/etc', '--dir=/tmp:tmp'], l.isolate_option_list
    assert_equal true, l.input_redirect
    assert_equal '', CafeJudge::Envelope.new(sample).language.isolate_options
    assert_equal [], CafeJudge::Envelope.new(sample).language.isolate_option_list
  end

  test 'a string for isolate_options is refused' do
    both_validators do
      e = sample; e['language']['isolate_options'] = '-d /etc'
      assert invalid?(e)
    end
  end

  test 'a missing input_redirect is refused' do
    both_validators do
      e = sample; e['language'].delete('input_redirect')
      assert invalid?(e)
    end
  end

  test 'cost needs the estimate, lease and server need their fields' do
    both_validators do
      e = sample; e['job']['cost'] = { 'testcases' => 1, 'time_limit' => 1.0, 'estimate_s' => 1.0 }
      e['job']['lease'] = { 'token' => 't', 'expires_at' => '2026-12-25T00:00:00Z' }
      e['server'] = { 'name' => 's', 'base_url' => 'https://x' }
      refute invalid?(e)
      e['job']['cost'].delete('estimate_s'); assert invalid?(e)
      e = sample; e['job']['lease'] = { 'token' => 't' }; assert invalid?(e)
      e = sample; e['server'] = { 'name' => 's' }; assert invalid?(e)
    end
  end

  test 'a sha256 must be 64 lowercase hex digits in the files form' do
    both_validators do
      ref = ->(sha) { { 'sha256' => sha, 'bytes' => 1 } }
      good = 'a' * 64
      tc = [{ 'id' => 1, 'num' => 1, 'code_name' => 'a', 'group' => 1, 'weight' => 1, 'input' => ref.(good), 'answer' => ref.(good) }]
      e = sample(testcases: tc)
      e['dataset']['files'] = { 'managers' => [], 'initializers' => [], 'data_files' => [] }
      refute invalid?(e, files: true)
      e['dataset']['testcases'][0]['input'] = ref.('A' * 64); assert invalid?(e, files: true)
      e['dataset']['testcases'][0]['input'] = ref.('abc'); assert invalid?(e, files: true)
    end
  end

  test 'a sha256 with a line break before or after it is refused by both validators (Ruby ^ and $ anchor a line)' do
    both_validators do |gem|
      ref = ->(sha) { { 'sha256' => sha, 'bytes' => 1 } }
      good = 'a' * 64
      ["#{good}\n", "x\n#{good}", "#{good}\nx", "\n#{good}"].each do |bad|
        tc = [{ 'id' => 1, 'num' => 1, 'code_name' => 'a', 'group' => 1, 'weight' => 1, 'input' => ref.(bad), 'answer' => ref.(good) }]
        e = sample(testcases: tc)
        e['dataset']['files'] = { 'managers' => [], 'initializers' => [], 'data_files' => [] }
        assert invalid?(e, files: true), "#{bad.inspect} accepted, gem=#{gem}"
      end
    end
  end
end
