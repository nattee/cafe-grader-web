require 'base64'
require 'digest'

# Builds the job envelope (CafeJudge::Envelope, spec 6.3) for one submission
# against one dataset, from the database. The compile and evaluate jobs of
# the legacy chain build one each (Compiler#compile, Evaluator#execute) and
# hand it to the library.
#
# `files: false` (the legacy adapter's form) leaves out the file sections;
# `files: true` names every dataset and testcase file by SHA-256 and size.
#
# Deferred to phase 1: sources over 256 KB are still inlined (spec 6.3
# switches to sha256 plus the file endpoint), and testcases stored only in
# text columns (no attached inp_file / ans_file) cannot build a `files: true`
# envelope.
class EnvelopeBuilder
  PROTOCOL = 1
  BLOB_SHA256 = ->(blob) { blob.open { |f| Digest::SHA256.file(f.path).hexdigest } }

  # A name the judge host makes a file or directory of, or puts on a
  # command line, must not contain '/' or a control character, and must not
  # be '.' or '..'. Three kinds of name, three rules on top of that:
  #   :code     a testcase code name (a directory of the submission directory,
  #             also part of a mount spec): no ':', no leading '-', and none
  #             of the directory names the submission directory itself uses
  #   :file     a file name (submission, main, initializer, attachments): no
  #             leading '-'
  #   :dataset  a dataset name (a link name): any leading character
  CODE_NAME_RESERVED = [Grader::JudgeSubmissionCompilePath, Grader::JUDGE_SUB_COMPILE_RESULT_PATH,
                        Grader::JudgeSubmissionBinPath, Grader::JudgeSubmissionSourcePath,
                        Grader::JUDGE_MANAGER_PATH, Grader::JudgeSubmissionLibPath].freeze
  NAME_RULES = {
    code: "a name must not contain '/', ':' or a control character, be '.', '..' or one of " \
          "#{CODE_NAME_RESERVED.join(', ')}, or start with '-'",
    file: "a name must not contain '/' or a control character, be '.' or '..', or start with '-'",
    dataset: "a name must not contain '/' or a control character, or be '.' or '..'"
  }.freeze

  def self.unusable_name?(kind, name)
    return true if %w[. ..].include?(name) || name.match?(%r{[/[:cntrl:]]})

    case kind
    when :code then name.start_with?('-') || name.include?(':') || CODE_NAME_RESERVED.include?(name)
    when :file then name.start_with?('-')
    else false
    end
  end

  UNUSABLE_NAME_MESSAGE_FOR_USER = "This problem's dataset has a file name the grader cannot use; ask the staff to fix it."

  def initialize(submission, dataset, testcases: nil, files: false, digest: BLOB_SHA256, priority: 0)
    @sub = submission
    @dataset = dataset
    @testcases = testcases
    @files = files
    @digest = digest
    @priority = priority
  end

  # The language section of a built-in program of engine:langcheck
  # (CafeJudge::LangCheck's `languages:`): what a submission in that language
  # gets, with the pretty name from the Language row when there is one, plus
  # 'ext', the extension of the program's source file.
  def self.langcheck_language(name)
    language = Language.find_by(name: name)
    new(nil, nil).send(:language_fields, name, language&.pretty_name || name)
                 .merge('ext' => language ? language.ext : name)
  end

  def build
    preload_files if @files
    check_names!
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

  # Every name of the dataset the judge host uses (all its testcases, not
  # only the envelope's: the dataset download prepares every testcase) is
  # checked before anything is prepared; one unusable name stops the job.
  def check_names!
    names_in_use.each do |kind, what, name|
      next unless self.class.unusable_name?(kind, name)

      raise GraderError.new("Dataset ##{@dataset.id}: the #{what} #{name.inspect} cannot be used on the judge host " \
                            "(#{NAME_RULES.fetch(kind)})",
                            submission_id: @sub.id, message_for_user: UNUSABLE_NAME_MESSAGE_FOR_USER)
    end
  end

  # [kind, what, name] for each name
  def names_in_use
    names = [[:file, 'submission file name', source_filename]]
    names << [:file, 'main file name', @dataset.main_filename] if @dataset.main_filename.present?
    names << [:file, 'initializer file name', @dataset.initializer_filename] if @dataset.initializer_filename.present?
    names << [:dataset, 'dataset name', @dataset.name] if @dataset.name.present? # the dsname_ link of JudgeBase#download_dataset
    names += @dataset.testcases.pluck(:code_name).select(&:present?).map { |code| [:code, 'testcase code name', code] }
    # each attachment as JudgeBase writes it: the checker by its filename,
    # the others by base + extension of the stored name
    names << [:file, 'checker file name', @dataset.checker.filename.to_s] if @dataset.checker.attached?
    { 'manager' => @dataset.managers, 'initializer' => @dataset.initializers, 'data file' => @dataset.data_files }.each do |what, files|
      names += files.map { |file| [:file, "#{what} file name", file.filename.base + file.filename.extension_with_delimiter] }
    end
    names
  end

  # Dataset#set_default (1 s, 512 MB) is not attached to any callback, so
  # a NULL column reaches the legacy engine as nil and fails there
  # (nil * 1024 for memory, nil arithmetic for the wall limit). The envelope
  # carries the documented defaults instead, so it always holds numbers.
  def column_time_limit = @dataset.time_limit || 1

  def time_limit = column_time_limit.to_f

  # The kill point and the wall clock are worked out on the column's decimal
  # and only then made floats: isolate gets the text of these numbers, and
  # on floats 1.1 + 0.2 is 1.3000000000000003 where the decimal column (and
  # the engine before the envelope) gave 1.3.
  def cpu_kill_s = IsolateRunner.kill_point_for(column_time_limit).to_f

  def wall_limit_s = IsolateRunner.wall_limit_for(column_time_limit).to_f

  def memory_limit = @dataset.memory_limit || 512

  def language = @sub.language

  def testcase_list = (@testcase_list ||= @testcases || @dataset.testcases.display_order.to_a)

  # Files form only (the legacy form's queries stay as they were): load every
  # attachment and blob once, and the stored digests in one query, instead of
  # a handful of queries per testcase.
  def preload_files
    preloader = ActiveRecord::Associations::Preloader
    preloader.new(records: testcase_list, associations: { inp_file_attachment: :blob, ans_file_attachment: :blob }).call
    preloader.new(records: [@dataset], associations: {
      checker_attachment: :blob, managers_attachments: :blob,
      initializers_attachments: :blob, data_files_attachments: :blob
    }).call
    return unless @digest == BlobDigest.method(:sha256_for)

    blobs = testcase_list.flat_map { |tc| [tc.inp_file_attachment, tc.ans_file_attachment] }
    blobs += [@dataset.checker_attachment, *@dataset.managers_attachments,
              *@dataset.initializers_attachments, *@dataset.data_files_attachments]
    ids = blobs.compact.map(&:blob_id)
    @known_digests = BlobDigest.where(blob_id: ids).pluck(:blob_id, :sha256).to_h
  end

  # As Evaluator#execute reads it: a judge host running this code on a
  # database not yet migrated to the column (2026-12-02) must still grade.
  def network_access = @dataset.has_attribute?(:network_access) && @dataset.network_access?

  def job_section
    {
      'kind' => 'grade', 'shadow' => false, 'priority' => @priority,
      'cost' => { 'testcases' => testcase_list.size, 'time_limit' => time_limit,
                  'estimate_s' => testcase_list.size * time_limit },
      'requires' => requires
    }
  end

  def requires
    out = ["lang:#{language.name}"]
    out << 'cg' if CafeJudge::LanguageProfile.for(language.name).need_cg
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

  def language_section = language_fields(language.name, language.pretty_name)

  # Language-level options only: the host's own are added by whoever runs the job.
  # (CafeJudge::LanguageProfile holds the values.)
  def language_fields(name, pretty_name)
    profile = CafeJudge::LanguageProfile.for(name)
    compile_limit = profile.compile_time_limit
    {
      'name' => name, 'pretty_name' => pretty_name,
      'exec_filename' => profile.exec_filename,
      'need_cg' => profile.need_cg,
      'isolate_options' => profile.isolate_options.split,
      'input_redirect' => profile.input_redirect,
      'process_limit' => profile.process_limit,
      'compile_process_limit' => profile.compile_process_limit,
      'compile_timeout_s' => compile_limit,
      'compile_wall_s' => IsolateRunner.wall_limit_for(compile_limit)
    }
  end

  def dataset_section
    out = {
      'id' => @dataset.id, 'problem_id' => problem.id, 'problem_name' => problem.name,
      'time_limit' => time_limit,
      'cpu_kill_s' => cpu_kill_s, 'wall_limit_s' => wall_limit_s,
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
    { 'sha256' => (@known_digests&.[](blob.id) || @digest.call(blob)), 'bytes' => blob.byte_size }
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
