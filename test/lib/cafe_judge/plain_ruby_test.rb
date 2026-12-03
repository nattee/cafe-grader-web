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
    script = <<~RUBY
      require 'zeitwerk'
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
      abort 'sink' unless sink.calls == [[:failed, :boom]]
      out, _e, _s, timed = CafeJudge::BoundedRun.call(['echo', 'hi'], timeout: 5)
      abort 'bounded' unless out == "hi\n" && !timed
      puts CafeJudge::HostConfig.name
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, '-e', script, Rails.root.join('lib/cafe_judge').to_s)
    assert status.success?, err
    assert_equal 'CafeJudge::HostConfig', out.strip
  end
end
