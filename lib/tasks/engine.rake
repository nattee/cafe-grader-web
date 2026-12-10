namespace :engine do
  desc 'Grade one existing submission end to end on this host (real isolate), report, then restore it. SUB=<id>|auto [BOX=99]'
  task smoke: :environment do
    sub_id = ENV['SUB'] or abort 'usage: bin/rails engine:smoke SUB=<submission id>|auto [BOX=99]   (pick a submission you are happy to see re-evaluated, or SUB=auto to let EngineSmokePicker choose; its stored grade is restored afterwards)'
    box = Integer(ENV.fetch('BOX', '99'))
    fmt = ->(g) { "#{g[:status]} points=#{g[:points]} comment=#{g[:grader_comment].inspect}" }

    if sub_id == 'auto'
      # The deploy pipeline's mode. Two SKIPPED exits (0) are deliberate: a
      # web-only host grades nothing, and a fresh host has nothing to regrade;
      # neither should block a deploy. An explicit SUB=<id> never skips.
      worker_id = Rails.configuration.worker[:worker_id]
      if GraderProcess.where(worker_id: worker_id, enabled: true).none?
        puts "SKIPPED: no enabled grader boxes for worker #{worker_id} on this host — nothing grades here, nothing to smoke"
        exit 0
      end
      picker = EngineSmokePicker.new
      sub = picker.pick
      unless sub
        puts 'SKIPPED: no suitable submission on this host — need done, regular, non-viva, full score, ' \
             "#{EngineSmokePicker::LANGUAGE_ORDER.join('/')} still accepted by its problem, " \
             'graded after its live dataset last changed, ' \
             "slowest testcase within #{(EngineSmokePicker::RUNTIME_MARGIN * 100).to_i}% of the time limit, " \
             "testcases x limit <= #{EngineSmokePicker::MAX_BUDGET_SECONDS}s"
        exit 0
      end
      puts "auto-picked submission #{sub.id}: #{picker.describe(sub)}"
    else
      sub = Submission.find(Integer(sub_id))
    end

    report = EngineSmoke.new(sub, box_id: box).run

    puts "submission #{report.submission_id}: #{sub.language.name}, problem #{sub.problem_id} #{sub.problem.name}, dataset #{report.dataset_id}, box #{box}"
    puts "  stored grade: #{fmt.call(report.before)}"
    report.evaluations.each { |e| puts "  tc #{e[:testcase_id]}: #{e[:result]} score=#{e[:score]} time=#{e[:time]}ms" }
    puts "  this run:     #{fmt.call(report.after)}"
    if report.error
      puts "  ERROR #{report.error.class}: #{report.error.message}"
      puts report.error.backtrace.first(6).map { |l| "    #{l}" }
      puts '  submission restored to its stored grade'
      exit 1
    end
    identical = %i[status points grader_comment].all? { |k| report.before[k].to_s == report.after[k].to_s }
    puts(identical ? '  verdict identical to the stored grade' : '  verdict DIFFERS from the stored grade — check the dataset has not changed since, then investigate')
    puts '  submission restored to its stored grade'
    exit 2 unless identical
  end

  desc 'Re-grade stored submissions in the real sandbox and compare with a saved run. SAVE=tmp/replay/<name>.json [LANGS=cpp,python] [PER=100 per language] [TYPES=custom_cafe,...] [PER_PROBLEM=10 per problem] [BOX=99]  |  AGAINST=tmp/replay/<name>.json [BOX=99]'
  task replay: :environment do
    box = Integer(ENV.fetch('BOX', '99'))
    replay = Replay::EngineReplay.new(box_id: box)
    list = ->(key) { ENV[key]&.split(',')&.map(&:strip)&.reject(&:empty?) }
    table = lambda do |records|
      records.group_by { |r| r[:evaluation_type] || r[:language] }.sort_by { |k, _| k.to_s }.each do |k, rs|
        puts format('  %-20s %5d submissions, %d errors', k, rs.size, rs.count { |r| r[:error] })
      end
    end
    progress = lambda do |r|
      fresh = r[:fresh]
      puts "  #{r[:submission_id]} #{r[:language]}/#{r[:evaluation_type]}: " +
           (r[:error] ? "ERROR #{r[:error]}" : "#{fresh[:grader_comment]} points=#{fresh[:points]} (stored #{r[:stored][:grader_comment]} #{r[:stored][:points]})")
    end

    abort 'give SAVE or AGAINST, not both' if ENV['AGAINST'] && ENV['SAVE']
    if ENV['AGAINST']
      path = ENV['AGAINST']
      abort "no such file: #{path}" unless File.exist?(path)
      saved = JSON.parse(File.read(path))
      baseline = (saved.is_a?(Hash) ? saved['records'] : saved).map(&:deep_symbolize_keys)
      puts "re-grading #{baseline.size} submissions from #{path} on box #{box}"
      subs = Submission.where(id: baseline.map { |r| r[:submission_id] }).index_by(&:id)
      missing = baseline.reject { |r| subs[r[:submission_id]] }
      puts "  #{missing.size} submissions of the baseline no longer exist" if missing.any?
      records = replay.run(baseline.filter_map { |r| subs[r[:submission_id]] }, &progress)
      result = Replay::EngineReplay.compare(baseline, records)
      table.call(records)
      allowed = ENV['MAX_TIMING'] ? Integer(ENV['MAX_TIMING']) : [5, (records.size * 0.04).ceil].max
      puts "exact #{result[:exact]}, benign #{result[:benign]}, timing #{result[:timing]} (allowed #{allowed}), mismatch #{result[:mismatch]}, " \
           "structural #{result[:structural]}, errored #{result[:errored]} (errors on both sides: #{result[:known_errors]}; baseline errors now fixed: #{result[:recovered]})"
      result[:details].reject { |d| d[:verdict] == :timing }.each do |d|
        puts "  #{d[:verdict].to_s.upcase} submission #{d[:submission_id]}: #{d.except(:submission_id, :verdict).compact.to_json}"
      end
      result[:details].select { |d| d[:verdict] == :timing }.each do |d|
        tcs = (d[:testcases] || []).select { |t| t[:kind] == :timing }.map { |t| "tc #{t[:testcase_id]} #{t[:from]}->#{t[:to]}" }
        puts "  TIMING submission #{d[:submission_id]}: #{tcs.join(', ')} (#{d[:grader_comment]&.join(' -> ')})"
      end
      exit 1 if (result[:mismatch] + result[:structural] + result[:errored]).positive? || result[:timing] > allowed
    elsif ENV['SAVE']
      path = ENV['SAVE']
      abort 'SAVE must be a path under tmp/ (result files hold ids and grades and are never committed)' unless Pathname.new(path).cleanpath.to_s.start_with?('tmp/')
      report = {}
      subs = Replay::EngineReplay.sample(languages: list.call('LANGS'), evaluation_types: list.call('TYPES'),
                                         per_group: Integer(ENV.fetch('PER', '100')),
                                         per_problem: Integer(ENV.fetch('PER_PROBLEM', '10')), report: report)
      report[:warnings].each { |w| puts "WARNING: #{w}" }
      puts "sampled #{subs.size} submissions; skipped #{report[:skipped_files]} datasets with files not in local storage " \
           "and #{report[:skipped_network]} with network access"
      records = replay.run(subs, &progress)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.pretty_generate({ coverage: report[:coverage], records: records }))
      table.call(records)
      puts 'coverage (problems: total / with files locally / yielding submissions / yielding none; submissions picked):'
      report[:coverage].each do |g, c|
        puts format('  %-20s %4d / %4d / %4d / %4d; %d', g, c[:problems_total], c[:problems_with_files],
                    c[:problems_with_submissions], c[:problems_without_submissions], c[:submissions])
      end
      puts "#{records.count { |r| r[:error] }} of #{records.size} records errored"
      puts "wrote #{records.size} records to #{path} (ids and grades: keep under tmp/replay/, never commit)"
    else
      abort 'usage: bin/rails engine:replay SAVE=tmp/replay/<name>.json [LANGS=cpp,python] [PER=100] [TYPES=custom_cafe,...] [PER_PROBLEM=10] [BOX=99]   or   AGAINST=tmp/replay/<name>.json [BOX=99]'
    end
  end

  desc 'Show the per-language settings this host needs (worker.yml `isolate_options:` incl. the checker and initializer boxes, `compiler_options:`, missing `compiler:` paths). WRITE=1 writes them to config/worker.yml'
  task detect: :environment do
    detector = CafeJudge::SandboxDetect.new(compilers: Rails.configuration.worker[:compiler] || {},
                                            judge_dir: LegacyHost.config.judge_dir, rails_root: Rails.root)
    detected = detector.all
    file = Rails.root.join('config', 'worker.yml')
    # per section, only the lines detection writes (the compiler section has many others)
    lines = CafeJudge::SandboxDetect::OWNED.merge(CafeJudge::SandboxDetect::SHARED) { |_, owned, shared| owned + shared }
    read = ->(conf) do
      lines.to_h { |section, langs| [section, (conf[section.to_sym] || {}).to_h.transform_keys(&:to_s).slice(*langs)] }
    end
    current = read.call(Rails.configuration.worker)
    show = ->(sections) do
      sections.each do |section, langs|
        next if langs.empty?
        puts "  #{section}:"
        langs.each { |lang, opts| puts %(    #{lang}: "#{opts}") }
      end
    end

    if detected.empty?
      puts 'detected: this host needs no extra options'
    else
      puts 'detected — this host needs, in the common section (`shared:`, or `default: &default` in an old file) of config/worker.yml:'
      show.call(detected)
    end
    detector.refused.each { |msg| puts "cannot propose — #{msg}" }
    detector.private_area_problems(Rails.configuration.worker[:isolate_options] || {}).each { |msg| puts "CONFIG #{msg}" }
    if current.values.all?(&:empty?)
      puts 'config/worker.yml has none of these lines'
    else
      puts 'config/worker.yml has:'
      show.call(current)
    end

    # Only the lines detection writes are compared and written; a line a
    # person added for another language stays. A SHARED line (checker,
    # initializer) only ever gains the mounts it lacks.
    changes = lines.flat_map do |section, langs|
      langs.filter_map do |lang|
        want = detected.dig(section, lang)
        if CafeJudge::SandboxDetect::SHARED.fetch(section, []).include?(lang)
          want = detector.merged_line(current[section][lang], want)
          want = nil if want.empty?
        end
        [section, lang, want] unless current[section][lang].to_s == want.to_s
      end
    end
    if changes.empty?
      puts 'worker.yml is up to date'
      next
    end
    puts 'to change:'
    changes.each { |section, lang, want| puts "  #{section} #{lang}: #{current[section][lang].inspect} -> #{want.inspect}" }
    unless ENV['WRITE'] == '1'
      puts 'not written — run `bin/rails engine:detect WRITE=1` to update config/worker.yml, then restart the graders'
      exit 1
    end

    original = File.read(file)
    patched = changes.reduce(original) { |text, (section, lang, want)| CafeJudge::WorkerConfigPatch.apply(text, lang, want, section: section) }
    File.write(file, patched)
    # Read the file back the way Rails does; put the old text back if the
    # edit did not produce exactly the detected values.
    reread = read.call(Rails.application.config_for(:worker))
    unless changes.all? { |section, lang, want| reread[section][lang].to_s == want.to_s }
      File.write(file, original)
      abort "the edit of #{file} did not read back as expected (#{reread.inspect}); file restored, nothing changed"
    end
    puts "written to #{file} — restart the graders to use it, then `bin/rails engine:langcheck`"
  end

  desc 'Compile and run a built-in program per language, a script checker per interpreter (checker:ruby, checker:python) in the checker box and a Ruby initializer (initializer:ruby) in the initializer box, in the real sandbox. [ONLY=java,cpp,checker:ruby] [BOX=99] [SKIP_WEB_ONLY=1]'
  task langcheck: :environment do
    box = Integer(ENV.fetch('BOX', '99'))
    worker_id = Rails.configuration.worker[:worker_id]
    # The deploy pipeline's mode, as in engine:smoke: a web-only host grades nothing.
    if ENV['SKIP_WEB_ONLY'] == '1' && GraderProcess.where(worker_id: worker_id, enabled: true).none?
      puts "SKIPPED: no enabled grader boxes for worker #{worker_id} on this host — nothing grades here"
      exit 0
    end
    languages = ENV['ONLY'] ? ENV['ONLY'].split(',').map(&:strip) : CafeJudge::LangCheck.languages

    judge = Compiler.new(worker_id, box)
    host = LegacyHost.config
    results = CafeJudge::LangCheck.new(host: host, box_id: box, languages: EnvelopeBuilder.method(:langcheck_language),
                                       log: judge.method(:judge_log)).run(languages)
    label = { pass: 'PASS', fail: 'FAIL', not_configured: 'not configured' }
    width = [8, *results.map { |r| r.language.size }].max
    results.each do |r|
      line = "  #{r.language.ljust(width)} #{label[r.verdict]}"
      line += " (#{r.phase})" if r.verdict == :fail
      line += " — #{r.detail}" if r.detail
      puts line
      puts "#{' ' * (width + 3)}isolate options: #{r.options}" if r.verdict == :fail && r.options.present?
    end

    worker_conf = Rails.configuration.worker
    config_problems = CafeJudge::SandboxDetect.new(compilers: worker_conf[:compiler] || {}, judge_dir: host.judge_dir,
                                                   rails_root: Rails.root).problems(
      effective: ->(lang) { CafeJudge::LanguageProfile.for(lang).isolate_options_with(host) },
      host: worker_conf[:isolate_options] || {}, compiler: worker_conf[:compiler_options] || {})
    config_problems += CafeJudge::SandboxDetect.new(compilers: {}).private_area_problems(worker_conf[:isolate_options] || {})
    config_problems.each { |msg| puts "  CONFIG #{msg}" }

    failed = results.count { |r| r.verdict == :fail }
    puts "#{results.count { |r| r.verdict == :pass }} pass, #{failed} fail, " \
         "#{results.count { |r| r.verdict == :not_configured }} not configured (box #{box}); " \
         'not covered: digital, postgres, archive, text'
    puts "  sandbox network: #{CafeJudge::SandboxNetwork.check_line(box_id: box, host: host).last}"
    exit 1 if failed.positive? || config_problems.any?
  end

  desc 'Read-only: count the testcase code names, dataset names and file names in this database that the judge host refuses (EnvelopeBuilder name rule), with the problem ids; exit 1 if any'
  task namecheck: :environment do
    found = NameScan.call
    labels = { code: 'testcase code name(s)', dataset: 'dataset name(s)', file: 'file name(s)' }
    NameScan::KINDS.each do |kind|
      ids = found.fetch(kind)
      puts "#{ids.size} problem(s) with a refused #{labels.fetch(kind)}#{": #{ids.join(', ')}" unless ids.empty?}"
    end
    exit(found.values.all?(&:empty?) ? 0 : 1)
  end

  reset_datasets_warning = "Preparing a dataset again runs its setup SQL again: a testcase whose SQL does not drop its tables first then holds every row twice, and its answers come out wrong. Look at such datasets' tables before the rejudge."
  desc "Prepare this host's PostgreSQL datasets again (download, PostgreSQL check, initializer) on each one's next job, e.g. after the network gate changed. Run it when no PostgreSQL submission is being judged on this host: the dataset is prepared again. TYPE=postgres CONFIRM=1"
  task reset_datasets: :environment do
    abort 'usage: bin/rails engine:reset_datasets TYPE=postgres [CONFIRM=1]   (only TYPE=postgres is known)' unless ENV['TYPE'] == 'postgres'
    worker_id = Rails.configuration.worker[:worker_id]
    rows = WorkerDataset.postgres_of_worker(worker_id)
    count = rows.count
    unless ENV['CONFIRM'] == '1'
      puts "#{count} PostgreSQL dataset(s) are prepared on worker #{worker_id}; nothing changed — " \
           'run with CONFIRM=1 to have each prepared again on its next job'
      puts reset_datasets_warning
      exit(count.zero? ? 0 : 1)
    end
    deleted = rows.delete_all
    puts "reset #{deleted} PostgreSQL dataset(s) on worker #{worker_id}: the next job of each prepares it again " \
         '(download, PostgreSQL check, initializer). Rejudge the submissions that got a grader error or wrong answers meanwhile.'
    puts reset_datasets_warning
  end

  desc 'Write the firewall rule that limits sandboxed programs to worker.yml `sandbox_network: allow:`. CHECK=1 tests the installed rule [BOX=99, a box no running grader uses]'
  task netgate: :environment do
    if ENV['CHECK'] == '1'
      verdict, text = CafeJudge::SandboxNetwork.check_line(box_id: Integer(ENV.fetch('BOX', '99')), host: LegacyHost.config)
      puts text
      exit 1 unless verdict == :proven
      next
    end

    host = LegacyHost.config
    begin
      rule, unit = CafeJudge::SandboxNetwork.write_install_files(Rails.root.join('tmp', 'netgate'), host)
    rescue CafeJudge::SandboxNetwork::BadEntry => e
      puts e.message
      exit 1
    end
    if CafeJudge::SandboxNetwork.postgres_endpoint(host)
      puts "added #{CafeJudge::SandboxNetwork::POSTGRES_ENDPOINT.join(':')} for PostgreSQL datasets (sandbox_network: postgres: true): " \
           'their dataset initializers and submissions connect there'
    else
      puts 'PostgreSQL datasets will not run on this host once the rule is installed: a dataset that this host prepares ' \
           "then stops with the grader error \"#{CafeJudge::InitializerRun::POSTGRES_MESSAGE}\" " \
           "(students see \"#{CafeJudge::InitializerRun::POSTGRES_MESSAGE_FOR_USER}\"), and one it prepared before " \
           'gives wrong answers. Set `sandbox_network: postgres: true` in worker.yml if this host grades them.'
    end
    puts 'That check runs only when a worker first prepares a dataset. On a host that grades PostgreSQL datasets, set ' \
         '`postgres: true` BEFORE installing the rule; otherwise, once it is set and the rule reinstalled, run ' \
         '`bin/rails engine:reset_datasets TYPE=postgres CONFIRM=1` so they are prepared again, and rejudge the ' \
         'submissions that got the grader error or wrong answers meanwhile.'
    puts "wrote #{rule} and #{unit}", '', File.read(rule), 'Install it (needs root, run by a person):'
    puts <<~CMDS
      sudo install -m 644 #{rule} /etc/cafe-sandbox.nft
      sudo install -m 644 #{unit} /etc/systemd/system/cafe-sandbox-netgate.service
      sudo systemctl daemon-reload
      sudo systemctl enable --now cafe-sandbox-netgate.service
      sudo systemctl restart cafe-sandbox-netgate.service
      bin/rails engine:netgate CHECK=1
    CMDS
    puts 'Then restart the graders: they read worker.yml only at start.',
         'Rerun this task and these commands after every change of the list.',
         'Check once: `sudo ss -xlp | grep -F \' @\'` lists local sockets a network program can also reach.'
    CafeJudge::SandboxNetwork.share_net_warnings(host).each { |w| puts "WARNING: #{w}" }
  end
end
