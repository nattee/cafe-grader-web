require 'base64'
require 'digest'

# Builds the job envelope (CafeJudge::Envelope, spec 6.3) for one submission
# against one dataset, from the database. Nothing on the grading path calls
# it yet; the legacy chain still reads the records itself.
#
# `files: false` (the legacy adapter's form) leaves out the file sections;
# `files: true` names every dataset and testcase file by SHA-256 and size.
#
# Deferred to phase 1: sources over 256 KB are still inlined (spec 6.3
# switches to sha256 plus the file endpoint), and testcases stored only in
# text columns (no attached inp_file / ans_file) cannot build a `files: true`
# envelope.
class EnvelopeBuilder
  include JudgeBase

  PROTOCOL = 1
  BLOB_SHA256 = ->(blob) { blob.open { |f| Digest::SHA256.file(f.path).hexdigest } }

  def initialize(submission, dataset, testcases: nil, files: false, digest: BLOB_SHA256)
    @sub = submission
    @dataset = dataset
    @testcases = testcases
    @files = files
    @digest = digest
  end

  def build
    {
      'protocol' => PROTOCOL,
      'job' => job_section,
      'submission' => submission_section,
      'language' => language_section,
      'dataset' => dataset_section
    }
  end

  private

  def problem = @dataset.problem

  # Dataset#set_default (1 s, 512 MB) is not attached to any callback, so
  # a NULL column reaches the legacy engine as nil and fails there
  # (nil * 1024 for memory, nil arithmetic for the wall limit). The envelope
  # carries the documented defaults instead, so it always holds numbers.
  def time_limit = (@dataset.time_limit || 1).to_f

  def memory_limit = @dataset.memory_limit || 512

  def language = @sub.language

  def testcase_list = @testcases || @dataset.testcases.display_order.to_a

  # As Evaluator#execute reads it: a judge host running this code on a
  # database not yet migrated to the column (2026-12-02) must still grade.
  def network_access = @dataset.has_attribute?(:network_access) && @dataset.network_access?

  def job_section
    {
      'kind' => 'grade', 'shadow' => false,
      'cost' => { 'testcases' => testcase_list.size, 'time_limit' => time_limit },
      'requires' => requires
    }
  end

  def requires
    out = ["lang:#{language.name}"]
    out << 'cg' if isolate_need_cg_by_lang(language.name)
    out << 'postgres' if language.name == 'postgres'
    out << 'net' if network_access
    out
  end

  def submission_section
    { 'id' => @sub.id, 'language' => language.name,
      'source' => source_section.merge('filename' => source_filename) }
  end

  def source_section
    src = @sub.source.to_s
    return { 'inline' => src } if src.encoding == Encoding::UTF_8 && src.valid_encoding?

    { 'inline' => Base64.strict_encode64(src.b), 'encoding' => 'base64' }
  end

  # The submission's file name (the rule of the legacy Compiler#get_submission_filename):
  # the problem's, else the language's default.
  def source_filename
    if problem.with_managers? && problem.submission_filename.blank?
      raise GraderError.new('Manager Error: no submission filename', submission_id: @sub.id)
    end

    problem.submission_filename.blank? ? language.default_submission_filename : problem.submission_filename
  end

  # Language-level options only: the host's own are added by whoever runs the job.
  def language_section
    compile_limit = compile_time_limit_by_lang(language.name)
    {
      'name' => language.name, 'pretty_name' => language.pretty_name,
      'exec_filename' => problem.exec_filename(language),
      'need_cg' => isolate_need_cg_by_lang(language.name),
      'isolate_options' => builtin_isolate_options(language.name),
      'compile_timeout_s' => compile_limit,
      'compile_wall_s' => IsolateRunner.wall_limit_for(compile_limit)
    }
  end

  def dataset_section
    out = {
      'id' => @dataset.id, 'problem_id' => problem.id, 'problem_name' => problem.name,
      'time_limit' => time_limit,
      'cpu_kill_s' => IsolateRunner.kill_point_for(time_limit),
      'wall_limit_s' => IsolateRunner.wall_limit_for(time_limit),
      'memory_limit' => memory_limit, 'network_access' => network_access,
      'evaluation_type' => @dataset.evaluation_type, 'score_type' => @dataset.score_type,
      'compilation_type' => problem.compilation_type,
      'main_filename' => @dataset.main_filename.presence,
      'initializer_filename' => @dataset.initializer_filename.presence
    }
    out['files'] = files_section if @files
    out['testcases'] = testcase_list.map { |tc| testcase_section(tc) }
    out
  end

  def files_section
    files = {}
    files['checker'] = named_file(@dataset.checker, '0755') if @dataset.checker.attached?
    files['managers'] = @dataset.managers.map { |a| named_file(a, '0644') }
    files['initializers'] = @dataset.initializers.map { |a| named_file(a, '0755') }
    files['data_files'] = @dataset.data_files.map { |a| named_file(a, '0644') }
    files
  end

  def named_file(attachment, mode)
    { 'name' => attachment.filename.to_s }.merge(file_ref(attachment)).merge('mode' => mode)
  end

  def file_ref(attachment)
    blob = attachment.blob
    { 'sha256' => @digest.call(blob), 'bytes' => blob.byte_size }
  end

  def testcase_section(tc)
    out = { 'id' => tc.id, 'num' => tc.num, 'code_name' => tc.code_name, 'group' => tc.group, 'weight' => tc.weight }
    if @files
      %w[inp_file ans_file].zip(%w[input answer]).each do |attached, key|
        raise GraderError.new("Testcase #{tc.id} has no #{key} file", submission_id: @sub.id) unless tc.public_send(attached).attached?

        out[key] = file_ref(tc.public_send(attached))
      end
    end
    out
  end
end
