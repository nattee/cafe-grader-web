require 'test_helper'
require 'open3'

class CafeJudgePlainRubyTest < ActiveSupport::TestCase
  FORBIDDEN = /\bRails\b|ActiveRecord|ActiveSupport|ActiveStorage|\.blank\?|\.present\?|\.presence\b|\.truncate\(|Time\.zone|\.html_safe/
  test 'no library file names Rails or an ActiveSupport extension' do
    offenders = Dir[Rails.root.join('lib/cafe_judge/**/*.rb')].flat_map do |f|
      File.readlines(f).each_with_index.filter_map { |line, i| "#{f}:#{i + 1}" if line !~ /^\s*#/ && line =~ FORBIDDEN }
    end
    assert_empty offenders
  end

  test 'the library loads and eager-loads in a Ruby process without Rails' do
    script = <<~'RUBY'
      require 'zeitwerk'
      require 'tmpdir'
      module CafeJudge; end
      loader = Zeitwerk::Loader.new
      loader.push_dir(ARGV[0], namespace: CafeJudge)
      loader.setup
      loader.eager_load
      abort 'Rails is loaded' if defined?(Rails) || defined?(ActiveSupport)
      begin
        CafeJudge::Envelope.validate!({})
        abort 'an empty envelope was accepted'
      rescue CafeJudge::Envelope::Invalid
        nil
      end
      abort 'box paths' unless CafeJudge::BoxPaths::STDOUT_FILE.to_s == '/output/stdout.txt'
      abort 'checker result' unless CafeJudge::CheckerResult.by_score(score: 1).result == :correct
      abort 'isolate' unless CafeJudge::Isolate.new(path: 'isolate', box_id: 1).command_for('x').include?('--run -b 1')
      sink = CafeJudge::RecordingSink.new
      sink.failed(:boom)
      abort 'detect' unless CafeJudge::SandboxDetect.new(compilers: {}, which: ->(_) { nil }).all.empty?
      abort 'profile' unless CafeJudge::LanguageProfile.for('go').compile_time_limit == 30 && CafeJudge::LanguageProfile.for('x').exec_filename == 'submission'
      abort 'patch' unless CafeJudge::WorkerConfigPatch.apply("shared:\n  a: 1\n", 'java', '-d /x').include?('java: "-d /x"')
      abort 'sink' unless sink.calls == [[:failed, :boom]]
      out, _e, _s, timed = CafeJudge::BoundedRun.call(['echo', 'hi'], timeout: 5)
      abort 'bounded' unless out == "hi\n" && !timed
      # every language's compiler, every hook, on a box that always succeeds
      box = Class.new do
        def setup(_cg = false) = nil
        def cleanup(_cg = false) = nil

        def run(prog, output: {}, **)
          File.write(File.join(output.values.first.to_s, 'cafe_code.pyc'), '') unless prog.start_with?('/usr/bin/chmod')
          ['', '', nil, { 'exitcode' => 0 }]
        end
      end.new
      Dir.mktmpdir do |dir|
        root = Pathname.new(dir)
        keys = CafeJudge::Compiler::COMPILER_PATH_KEYS.values.flatten.uniq
        keys.each { |k| File.write(root + k.to_s, '') }
        host = CafeJudge::HostConfig.from_hash({ compiler: keys.to_h { |k| [k, (root + k.to_s).to_s] } }, builtin_checker_dir: dir)
        (CafeJudge::Compiler::COMPILER_PATH_KEYS.keys + %w[archive text]).each do |lang|
          base = root + ('ws_' + lang)
          ws = CafeJudge::Workspace.new(source_dir: base + 's', manager_dir: base + 'm', compile_dir: base + 'c',
                                        compile_result_dir: base + 'r', init_config_file: base + 'pg.yml', testcases: {})
          [ws.source_dir, ws.manager_dir, ws.compile_dir, ws.compile_result_dir].each(&:mkpath)
          File.write(ws.init_config_file, 'table_name_translation: [t]')
          exec = { 'cpp' => 'a.out', 'python' => 'cafe_code.py', 'java' => 'run.sh', 'digital' => 'run.sh' }.fetch(lang, 'submission')
          envelope = CafeJudge::Envelope.new(
            'protocol' => 1, 'job' => { 'kind' => 'grade', 'requires' => [] },
            'submission' => { 'id' => 1, 'language' => lang, 'source' => { 'inline' => 'public class A {}', 'filename' => 'main.src' } },
            'language' => { 'name' => lang, 'pretty_name' => nil, 'exec_filename' => exec, 'need_cg' => false, 'process_limit' => 1, 'compile_process_limit' => 64,
                            'isolate_options' => '', 'compile_timeout_s' => 10, 'compile_wall_s' => 21 },
            'dataset' => { 'id' => 1, 'problem_id' => 1, 'problem_name' => 'p', 'time_limit' => 1, 'cpu_kill_s' => 1.2,
                           'wall_limit_s' => 3, 'memory_limit' => 64, 'network_access' => false, 'evaluation_type' => 'default',
                           'score_type' => 'sum', 'compilation_type' => 'self_contained', 'main_filename' => nil,
                           'initializer_filename' => nil, 'testcases' => [] })
          result = CafeJudge::Compiler.for(lang).new(envelope: envelope, host: host, workspace: ws, box_id: 1, isolate: box).compile
          abort('compile ' + lang) unless result.ok
        end
      end
      # the network gate, the text helpers, the checker, the evaluator and langcheck
      net = CafeJudge::HostConfig.from_hash({ sandbox_network: { allow: ['192.0.2.10:443'] }, isolate_options: { python: '--share-net' } },
                                            builtin_checker_dir: '/c')
      abort 'gate list' unless CafeJudge::SandboxNetwork.allow_list(net) == [['192.0.2.10', 443]]
      abort 'gate rule' unless CafeJudge::SandboxNetwork.ruleset(allow: CafeJudge::SandboxNetwork.rule_pairs(net), uids: 1..2).include?('192.0.2.10')
      abort 'gate warning' unless CafeJudge::SandboxNetwork.share_net_warnings(net).size == 1
      abort 'text' unless CafeJudge::Text.cut('x' * 300, 250).end_with?('...') && CafeJudge::Text.blank_string?(" \u3000")
      Dir.mktmpdir do |dir|
        root = Pathname.new(dir)
        paths = CafeJudge::TestcasePaths.new(input_dir: root + 'in', input_file: root + 'in/input.txt', answer_file: root + 'answer.txt',
                                             output_dir: root + 'out', output_file: root + 'out/stdout.txt',
                                             meta_file: root + 'meta.txt', stderr_file: root + 'stderr.txt')
        [paths.input_dir, paths.output_dir].each(&:mkpath)
        File.write(paths.input_file, "1 2\n")
        File.write(paths.answer_file, "3\n")
        envelope = CafeJudge::Envelope.new(
          'protocol' => 1, 'job' => { 'kind' => 'grade', 'requires' => [] },
          'submission' => { 'id' => 1, 'language' => 'cpp', 'source' => { 'inline' => '', 'filename' => 'a.cpp' } },
          'language' => { 'name' => 'cpp', 'pretty_name' => 'C++', 'exec_filename' => 'a.out', 'need_cg' => false, 'process_limit' => 1, 'compile_process_limit' => 64,
                          'isolate_options' => '', 'compile_timeout_s' => 10, 'compile_wall_s' => 21 },
          'dataset' => { 'id' => 1, 'problem_id' => 1, 'problem_name' => 'p', 'time_limit' => 1, 'cpu_kill_s' => 1.2,
                         'wall_limit_s' => 3, 'memory_limit' => 64, 'network_access' => false, 'evaluation_type' => 'default',
                         'score_type' => 'sum', 'compilation_type' => 'self_contained', 'main_filename' => nil,
                         'initializer_filename' => nil, 'testcases' => [{ 'id' => 7, 'num' => 1 }] })
        ws = CafeJudge::Workspace.new(run_bin_dir: root, data_dir: root, testcases: { 7 => paths })
        program = Class.new do
          def setup(_cg = false) = nil
          def cleanup(_cg = false) = nil

          def run(prog, output: {}, **)
            File.write(File.join(output.values.first.to_s, 'stdout.txt'), "3\n") unless prog.start_with?('/usr/bin/chmod')
            ['', '', nil, { 'time' => BigDecimal('0.01'), 'max-rss' => BigDecimal('5') }]
          end
        end.new
        tc = envelope.dataset.testcases.first
        result = CafeJudge::Evaluator.new(envelope: envelope, host: host = CafeJudge::HostConfig.from_hash({}, builtin_checker_dir: dir),
                                          workspace: ws, box_id: 1, isolate: program).run_testcase(tc)
        abort 'evaluate' unless result.fields[:result] == :correct && result.isolate_status.nil?
        abort 'check' unless CafeJudge::Checker.new(envelope: envelope, host: host, workspace: ws).check(tc).result == :correct
        langcheck = CafeJudge::LangCheck.new(host: host, languages: ->(_) { raise 'not reached' })
        abort 'langcheck' unless langcheck.check('cpp').verdict == :not_configured
      end
      puts CafeJudge::HostConfig.name
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, '-e', script, Rails.root.join('lib/cafe_judge').to_s)
    assert status.success?, err
    assert_equal 'CafeJudge::HostConfig', out.strip
  end
end
