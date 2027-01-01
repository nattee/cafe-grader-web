# The test suites live in two parallel worlds: minitest in test/ (models,
# integration, system) and RSpec in spec/ (the rswag API specs, which double
# as the Swagger docs). `bin/rails test` runs only the former and `rspec`
# only the latter, so a green run of either says nothing about the other.
# `check` is the one command that runs both, plus the swagger freshness
# guard. System tests are excluded (slow, need Chrome) — run them with
# `bin/rails test:system`.
#
# Named `check` because Rails already owns `test:all` (all minitest
# including system tests).
desc "Run all test suites: minitest (test/), RSpec API specs (spec/), swagger freshness"
task :check do
  steps = [
    ["minitest (test/)",        %w[bin/rails test]],
    ["RSpec API specs (spec/)", %w[bundle exec rspec]],
    ["swagger freshness",       %w[bin/rails swagger:verify]]
  ]

  failed = []
  steps.each do |name, cmd|
    puts "\n== #{name}: #{cmd.join(' ')} =="
    failed << name unless system(*cmd)
  end

  abort "\ncheck FAILED: #{failed.join(', ')}" if failed.any?
  puts "\ncheck: all green"
end

namespace :swagger do
  desc "Fail if swagger/v1/swagger.yaml or swagger/judge/v1.yaml is stale (API specs changed without rswag:specs:swaggerize)"
  task :verify do
    paths = %w[swagger/v1/swagger.yaml swagger/judge/v1.yaml].map { |f| Rails.root.join(f) }
    before = paths.map { |path| File.exist?(path) ? File.read(path) : nil }

    puts "(regenerating via rswag:specs:swaggerize to compare...)"
    unless system("bin/rails", "rswag:specs:swaggerize", out: File::NULL)
      abort "swagger:verify FAILED: rswag:specs:swaggerize itself failed — are the API specs failing?"
    end

    stale = paths.each_index.reject { |i| File.exist?(paths[i]) && File.read(paths[i]) == before[i] }
    if stale.empty?
      paths.each { |path| puts "swagger:verify: #{path.relative_path_from(Rails.root)} is up to date" }
    else
      # the regenerated (correct) files are left in place on purpose: to fix
      # the failure, just review and commit them
      abort "swagger:verify FAILED: #{stale.map { |i| paths[i].relative_path_from(Rails.root) }.join(', ')} was stale. " \
            "Regenerated — review and commit."
    end
  end
end
