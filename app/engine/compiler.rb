require 'pathname'
require 'net/http'

# The compile job of the legacy chain. The compile itself — the sandbox run,
# each language's command line and run script — is the library's
# (CafeJudge::Compiler and its subclasses, lib/cafe_judge/compiler/). This
# class does what is the legacy host's: it fills the judge directories the
# way the chain always has (prepare_submission_directory, the dataset
# download of prepare_worker_dataset), builds the envelope from the database,
# calls the library, uploads what it produced for the evaluate jobs, and
# writes the outcome to the submission through ActiveRecordSink.
class Compiler
  include JudgeBase
  include Rails.application.routes.url_helpers

  def validate
    raise GraderError.new("Sub ##{@sub.id} cannot find dataset ",
                          submission_id: @sub.id) unless @working_dataset
  end

  # A host with no compiler for the language stops before anything is
  # prepared; see CafeJudge::Compiler.configuration_error.
  def ensure_compiler_configured
    error = CafeJudge::Compiler.configuration_error(@sub.language.name, @sub.language.pretty_name, LegacyHost.config)
    ActiveRecordSink.new(@sub).failed(error) if error
  end

  # main compile function
  # return EngineResponse::Result
  # chain_id: the compile job's chain, checked before the binary and status
  # are written (see JudgeBase#superseded?)
  def compile(submission, dataset, chain_id: nil)
    @sub = submission
    @working_dataset = dataset
    # validate the pre-condition
    validate
    ensure_compiler_configured
    sink = ActiveRecordSink.new(@sub)
    envelope = CafeJudge::Envelope.new(EnvelopeBuilder.new(@sub, dataset, testcases: []).build)

    prepare_submission_directory(@sub)
    prepare_worker_dataset(@working_dataset, :all)

    begin
      result = library_compiler(envelope).compile
    rescue CafeJudge::Compiler::PostCompileError => e
      # post_compile used to run after this check; a superseded chain never reached it
      return superseded_result if superseded?(chain_id)
      sink.failed(e)
    rescue CafeJudge::Error => e
      sink.failed(e)
    end

    return superseded_result if superseded?(chain_id)

    if result.ok
      # the result should be at @compile_path
      begin
        upload_compiled_files
      rescue Net::HTTPExceptions => he
        raise GraderError.new("Error upload compiled file to server \"#{he}\"", submission_id: @sub.id)
      end

      sink.compiled(result)
      judge_log rb_sub(@sub) + Rainbow(' compilation completed successfully').color(COLOR_COMPILE_SUCCESS)
      return EngineResponse::Result.success(result_description: 'Compiled successfully')
    else
      # error in compilation
      judge_log rb_sub(@sub) + Rainbow(' compilation completed with error').color(COLOR_COMPILE_ERROR)
      sink.compiled(result)
      return EngineResponse::Result.success(result_description: 'Compilation error')
    end
  end

  def library_compiler(envelope)
    CafeJudge::Compiler.for(envelope.language.name)
                       .new(envelope: envelope, host: LegacyHost.config, workspace: library_workspace,
                            box_id: @box_id, log: method(:judge_log))
  end

  def upload_compiled_files
    uri = URI(Rails.configuration.worker[:hosts][:web]+worker_compiled_submission_path(@sub))
    hostname = uri.hostname
    port = uri.port

    req = Net::HTTP::Post.new(uri) # => #<Net::HTTP::Post POST>
    req['x-api-key'] = Rails.configuration.worker[:worker_passcode]
    files = []

    # load files
    compiled_files.each do |file|
      files << ['compiled_files[]', file]
      judge_log "Bundling compiled files #{file.path}"
    end

    # upload compiled files to server
    req.set_form files, 'multipart/form-data'
    res = Net::HTTP.start(hostname, port) do |http|
      resp = http.request(req)
      if resp.kind_of?(Net::HTTPSuccess)
        judge_log "Successful uploading of compiled files to the server"
      else
        judge_log "Error uploading compiled file to the server"
        # raise the exception
        resp.value
      end
    end
  end

  # What the compile left in @compile_path, opened for the upload: every
  # entry is opened without following a link (and without waiting on a
  # fifo), and only a regular file, by fstat of what was opened, is kept.
  def compiled_files
    Dir.glob(@compile_path + '*').filter_map do |fn|
      file = File.open(fn, File::RDONLY | File::NOFOLLOW | File::NONBLOCK)
      next file if file.stat.file?

      file.close
      judge_log "Not bundling #{fn}: not a regular file"
      nil
    rescue SystemCallError => e
      judge_log "Not bundling #{fn}: #{e.class}"
      nil
    end
  end

  # Every language compiles through this class; an unknown one is a grader
  # error here, before the job does anything.
  def self.get_compiler(sub)
    CafeJudge::Compiler.for(sub.language.name)
    self
  rescue CafeJudge::Error => e
    raise GraderError.new(e.message, submission_id: sub.id)
  end
end
