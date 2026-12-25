require 'test_helper'

class EnvelopeBuilderTest < ActiveSupport::TestCase
  setup do
    @sub = submissions(:add1_by_admin)
    @ds = @sub.problem.live_dataset
  end

  def builder_for_language(name, ext: name, **opts)
    lang = Language.find_by(name: name) || Language.create!(name: name, pretty_name: name.capitalize, ext: ext)
    @sub.language = lang
    EnvelopeBuilder.new(@sub, @ds, **opts)
  end

  test 'the default form has the spec fields and no file sections' do
    e = EnvelopeBuilder.new(@sub, @ds).build
    assert_equal 1, e['protocol']
    assert_equal @sub.id, e.dig('submission', 'id')
    assert_equal @sub.source.b, CafeJudge::Envelope.new(e).submission.source_bytes.b
    assert_equal @ds.testcases.count, e.dig('dataset', 'testcases').size
    refute e['dataset'].key?('files')
    assert_equal %w[grade], [e.dig('job', 'kind')]
    assert_equal false, e.dig('job', 'shadow')
    assert_nothing_raised { CafeJudge::Envelope.validate!(e) }
    assert_nothing_raised { JSON.generate(e) }
  end

  test 'a non-ASCII source (a Thai comment) comes back byte-identical' do
    @sub.source = "// ทดสอบ\nint main(){}\n"
    e = EnvelopeBuilder.new(@sub, @ds).build
    assert_nil e.dig('submission', 'source', 'encoding')
    assert_equal @sub.source.b, CafeJudge::Envelope.new(JSON.parse(JSON.generate(e))).submission.source_bytes.b
  end

  test 'NULL time and memory limits become the documented defaults, so the envelope holds numbers' do
    # legacy: Dataset#set_default is never called, so nil reaches isolate and fails there
    @ds.update_columns(time_limit: nil, memory_limit: nil)
    e = EnvelopeBuilder.new(@sub, Dataset.find(@ds.id)).build
    assert_equal [1.0, 512, 1.2, 3.0], e['dataset'].values_at('time_limit', 'memory_limit', 'cpu_kill_s', 'wall_limit_s')
    assert_equal 1.0, e.dig('job', 'cost', 'time_limit')
    assert_nothing_raised { CafeJudge::Envelope.validate!(e) }
  end

  test 'timing fields follow the rule of rev 2342' do
    @ds.update_columns(time_limit: 0.5)
    d = EnvelopeBuilder.new(@sub, @ds.reload).build['dataset']
    assert_in_delta 0.7, d['cpu_kill_s'], 1e-9
    assert_in_delta 2.0, d['wall_limit_s'], 1e-9
    assert_in_delta 0.5, d['time_limit'], 1e-9
  end

  # isolate gets the text of these numbers: worked out on the decimal
  # column, 1.1 s gives a kill point of 1.3, not the float 1.3000000000000003
  test 'the kill point and the wall clock print as their decimals' do
    { 1.1 => %w[1.1 1.3 3.2], 0.1 => %w[0.1 0.3 1.2], 0.37 => %w[0.37 0.57 1.74], 2 => %w[2.0 2.2 5.0] }.each do |limit, texts|
      @ds.update_columns(time_limit: limit)
      d = EnvelopeBuilder.new(@sub, @ds.reload).build['dataset']
      assert_equal texts, d.values_at('time_limit', 'cpu_kill_s', 'wall_limit_s').map(&:to_s), limit
      assert(d.values_at('time_limit', 'cpu_kill_s', 'wall_limit_s').all?(Float))
    end
  end

  test 'isolate options are a list, one option per element' do
    @sub.update_columns(language_id: languages(:Language_python).id)
    l = EnvelopeBuilder.new(@sub.reload, @ds).build['language']
    assert_kind_of Array, l['isolate_options']
    assert_equal CafeJudge::LanguageProfile.for('python').isolate_options.split, l['isolate_options']
    assert_equal CafeJudge::LanguageProfile.for('python').isolate_options,
                 CafeJudge::Envelope.new(EnvelopeBuilder.new(@sub, @ds).build).language.isolate_options
  end

  test 'input_redirect comes from the profile' do
    assert_equal true, EnvelopeBuilder.new(@sub, @ds).build.dig('language', 'input_redirect')
    assert_equal false, builder_for_language('digital').build.dig('language', 'input_redirect')
  end

  test 'cost carries the estimate and the job its priority' do
    @ds.update_columns(time_limit: 0.5)
    j = EnvelopeBuilder.new(@sub, @ds.reload, priority: -10).build['job']
    assert_in_delta @ds.testcases.count * 0.5, j.dig('cost', 'estimate_s'), 1e-9
    assert_equal(-10, j['priority'])
    assert_equal 0, EnvelopeBuilder.new(@sub, @ds).build.dig('job', 'priority')
  end

  test 'langcheck_language: the language section of a submission, plus the extension' do
    section = EnvelopeBuilder.langcheck_language('java')
    assert_equal builder_for_language('java').build['language'].merge('ext' => 'java'), section
    assert_equal({ 'name' => 'cobol', 'pretty_name' => 'cobol', 'exec_filename' => 'submission', 'need_cg' => false,
                   'isolate_options' => [], 'input_redirect' => true, 'process_limit' => 1, 'compile_process_limit' => 64, 'compile_timeout_s' => 10, 'compile_wall_s' => 21, 'ext' => 'cobol' },
                 EnvelopeBuilder.langcheck_language('cobol'), 'no Language row: the name stands in')
  end

  test "process limit: the language profile's number, 1 for a language that has none" do
    assert_equal 1, builder_for_language('cpp').build.dig('language', 'process_limit')
    assert_equal CafeJudge::LanguageProfile.for('java').process_limit, builder_for_language('java').build.dig('language', 'process_limit')
    assert_operator builder_for_language('java').build.dig('language', 'process_limit'), :>, 1
    assert_equal [64, 256, 512], %w[cpp java go].map { |l| builder_for_language(l).build.dig('language', 'compile_process_limit') }
  end

  test 'compile limits: 10 s CPU and 21 s wall, Go 30 and 61' do
    l = builder_for_language('cpp').build['language']
    assert_equal [10, 21], [l['compile_timeout_s'], l['compile_wall_s']]
    l = builder_for_language('go').build['language']
    assert_equal [30, 61], [l['compile_timeout_s'], l['compile_wall_s']]
  end

  test 'language options are language-level only: no host mount, no /my_lib' do
    saved = Rails.configuration.worker[:isolate_options]
    Rails.configuration.worker[:isolate_options] = { java: '-d /etc/java-21-openjdk', digital: '-d /my_lib=/opt/x' }
    assert_equal ['-d', '/etc/alternatives'], builder_for_language('java').build.dig('language', 'isolate_options')
    refute_includes builder_for_language('digital').build.dig('language', 'isolate_options').join(' '), '/my_lib'
  ensure
    saved ? Rails.configuration.worker[:isolate_options] = saved : Rails.configuration.worker.delete(:isolate_options)
  end

  test 'requires: language, cg, postgres, net' do
    assert_equal ['lang:cpp'], builder_for_language('cpp').build.dig('job', 'requires')
    assert_equal %w[lang:java cg], builder_for_language('java').build.dig('job', 'requires')
    assert_equal %w[lang:postgres cg postgres], builder_for_language('postgres').build.dig('job', 'requires')
    @ds.update_columns(network_access: true)
    assert_equal %w[lang:cpp net], builder_for_language('cpp').build.dig('job', 'requires')
  end

  # The compile job builds an envelope since the compile moved into the
  # library; a judge host must still compile against a database that does
  # not have the column yet, as Evaluator#execute already allows.
  test 'a database without the network_access column builds an envelope without network' do
    has = ->(name) { name.to_s != 'network_access' }
    @ds.stub(:has_attribute?, has) do
      @ds.stub(:network_access?, -> { raise NoMethodError, 'no column' }) do
        envelope = builder_for_language('cpp').build
        assert_equal false, envelope.dig('dataset', 'network_access')
        assert_equal ['lang:cpp'], envelope.dig('job', 'requires')
      end
    end
  end

  test 'a source that is not valid UTF-8 travels as base64 and comes back byte-identical' do
    # the DB column (utf8mb4) cannot hold such bytes, so the record is only
    # assigned, not saved: the builder reads the attribute
    @sub.source = "int main(){}\xFF\xFE".b
    e = EnvelopeBuilder.new(@sub, @ds).build
    assert_equal 'base64', e.dig('submission', 'source', 'encoding')
    assert_nothing_raised { JSON.generate(e) }
    assert_equal @sub.source.b, CafeJudge::Envelope.new(JSON.parse(JSON.generate(e))).submission.source_bytes.b
  end

  test 'archive and text languages build an envelope' do
    %w[archive text].each do |name|
      e = builder_for_language(name, ext: name == 'archive' ? 'zip' : 'txt').build
      assert_nothing_raised { CafeJudge::Envelope.validate!(e) }
      assert_nothing_raised { JSON.generate(e) }
      assert_equal "submission.#{name == 'archive' ? 'zip' : 'txt'}", e.dig('submission', 'source', 'filename')
    end
  end

  test 'testcases: limits the list' do
    one = @ds.testcases.display_order.first
    e = EnvelopeBuilder.new(@sub, @ds, testcases: [one]).build
    assert_equal [one.id], e.dig('dataset', 'testcases').map { |t| t['id'] }
  end

  test 'files: true names every file by SHA-256 and size' do
    @ds.testcases.each do |tc|
      tc.inp_file.attach(io: StringIO.new(tc.input.to_s), filename: 'in.txt')
      tc.ans_file.attach(io: StringIO.new(tc.sol.to_s), filename: 'ans.txt')
    end
    @ds.checker.attach(io: StringIO.new("#!/bin/sh\n"), filename: 'chk')
    e = EnvelopeBuilder.new(@sub, @ds, files: true, digest: ->(blob) { Digest::SHA256.hexdigest("blob#{blob.id}") }).build
    tc = e.dig('dataset', 'testcases').first
    assert_match(/\A[0-9a-f]{64}\z/, tc.dig('input', 'sha256'))
    assert_kind_of Integer, tc.dig('input', 'bytes')
    assert_equal '0755', e.dig('dataset', 'files', 'checker', 'mode')
    assert_nothing_raised { CafeJudge::Envelope.validate!(e, files: true) }
  end

  test 'the default digest reads the blob' do
    @ds.checker.attach(io: StringIO.new('abc'), filename: 'chk')
    assert_equal Digest::SHA256.hexdigest('abc'), EnvelopeBuilder::BLOB_SHA256.call(@ds.checker.blob)
  end

  test 'a with_managers problem without a submission filename raises the grader error of today' do
    @sub.problem.update_columns(compilation_type: Problem.compilation_types[:with_managers], submission_filename: nil)
    err = assert_raises(GraderError) { EnvelopeBuilder.new(@sub.reload, @ds).build }
    assert_equal 'Manager Error: no submission filename', err.message
  end

  # ---- names the judge host cannot use ----

  UNUSABLE = ['a/b', '.', '..', '-x', "a\nb", "a\tb"].freeze
  RULES = {
    'testcase code name' => :code, 'dataset name' => :dataset
  }.freeze

  def assert_unusable(what, name)
    kind = RULES.fetch(what, :file)
    err = assert_raises(GraderError, name.inspect) { EnvelopeBuilder.new(@sub.reload, Dataset.find(@ds.id)).build }
    assert_equal "Dataset ##{@ds.id}: the #{what} #{name.inspect} cannot be used on the judge host " \
                 "(#{EnvelopeBuilder::NAME_RULES.fetch(kind)})", err.message
    assert_equal ["This problem's dataset has a file name the grader cannot use; ask the staff to fix it.", @sub.id, true, true],
                 [err.message_for_user, err.submission_id, err.end_job, err.update_submission]
  end

  test 'an unusable testcase code name of any testcase of the dataset stops the build' do
    tc = @ds.testcases.first
    UNUSABLE.each do |name|
      tc.update_columns(code_name: name)
      assert_unusable('testcase code name', name)
    end
    ['a:b', 'compile', 'compile_result', 'bin', 'source', 'source_manager', 'lib'].each do |name|
      tc.update_columns(code_name: name)
      assert_unusable('testcase code name', name)
    end
    tc.update_columns(code_name: 'binary')
    assert_nothing_raised { EnvelopeBuilder.new(@sub.reload, Dataset.find(@ds.id)).build }
    tc.update_columns(code_name: '   ')
    assert_nothing_raised { EnvelopeBuilder.new(@sub, Dataset.find(@ds.id), testcases: []).build }
  end

  test 'an unusable submission, main or initializer file name stops the build' do
    UNUSABLE.each do |name|
      @sub.problem.update_columns(submission_filename: name)
      assert_unusable('submission file name', name)
    end
    @sub.problem.update_columns(submission_filename: nil)
    @ds.update_columns(main_filename: '..')
    assert_unusable('main file name', '..')
    @ds.update_columns(main_filename: nil, initializer_filename: '-init')
    assert_unusable('initializer file name', '-init')
  end

  test 'an unusable attachment name stops the build, checked in the form the judge host writes it' do
    @ds.managers.attach(io: StringIO.new(''), filename: '-m.cpp')
    @ds.update_columns(main_filename: nil) # attaching may name it the main file
    assert_unusable('manager file name', '-m.cpp')
    @ds.managers.purge
    @ds.data_files.attach(io: StringIO.new(''), filename: '-d.txt')
    assert_unusable('data file file name', '-d.txt')
  end

  test 'an unusable dataset name stops the build' do
    ['a/b', '..', "a\nb"].each do |name|
      @ds.update_columns(name: name)
      assert_unusable('dataset name', name)
    end
  end

  test 'a dataset name may hold a colon or start with a dash; a file name may hold a colon' do
    ['a:b', '-d'].each do |name|
      @ds.update_columns(name: name)
      assert_nothing_raised { EnvelopeBuilder.new(@sub.reload, Dataset.find(@ds.id)).build }
    end
    @sub.problem.update_columns(submission_filename: 'a:b.cpp')
    assert_nothing_raised { EnvelopeBuilder.new(@sub.reload, Dataset.find(@ds.id)).build }
  end

  test 'a name with spaces and other characters is usable' do
    @ds.testcases.first.update_columns(code_name: %(a b$c'd"e;f))
    @sub.problem.update_columns(submission_filename: 'my file (1).cpp')
    assert_nothing_raised { EnvelopeBuilder.new(@sub.reload, Dataset.find(@ds.id)).build }
  end
end
