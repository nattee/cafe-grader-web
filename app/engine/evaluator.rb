require 'net/http'

# The evaluate job of the legacy chain: one testcase of one submission. The
# run and the check themselves — the sandbox run with its command line, the
# verdict from isolate's meta, the checker — are the library's
# (CafeJudge::Evaluator and CafeJudge::Checker, lib/cafe_judge/). This class
# does what is the legacy host's: it fills the judge directories the way the
# chain always has (the prepare_* calls, the dataset download of
# prepare_worker_dataset, the download of the compiled program), builds the
# envelope from the database, calls the library, and writes the outcome to
# the Evaluation row through ActiveRecordSink.
class Evaluator
  include JudgeBase
  include Rails.application.routes.url_helpers

  # main run function
  # run the submission against the testcase
  # chain_id: the evaluate job's chain, checked before the evaluation row is
  # written (see JudgeBase#superseded?)
  def execute(sub, testcase, chain_id: nil)
    @sub = sub
    @testcase = testcase
    @working_dataset = @testcase.dataset
    host = LegacyHost.config
    sink = ActiveRecordSink.new(@sub, dataset: @working_dataset)
    envelope = CafeJudge::Envelope.new(EnvelopeBuilder.new(@sub, @working_dataset, testcases: [@testcase]).build)

    # a network dataset runs with the host network only behind a proven gate;
    # checked before anything is prepared, so a refusal leaves nothing behind
    # (the library checks again before its box, from the gate's 60-second proof)
    gate_error = CafeJudge::Evaluator.network_gate_error(envelope, host: host, box_id: @box_id, gate: LegacyHost::NetworkGate)
    sink.failed(gate_error) if gate_error

    # prepare data files
    prepare_submission_directory(@sub)
    prepare_dataset_directory(@working_dataset)
    prepare_worker_dataset(@working_dataset, :all)
    prepare_testcase_directory(@sub, @testcase)
    prepare_executable

    begin
      result = library_evaluator(envelope, host).run_testcase(envelope.dataset.testcases.first)
    rescue CafeJudge::Error => e
      sink.failed(e)
    end

    # Checked as late as possible: the run and the checker above can take
    # many seconds, and a rejudge in that time owns this row now.
    return superseded_result if superseded?(chain_id)

    sink.testcase(result)

    # save final result
    judge_log "#{rb_sub(@sub)} Testcase: #{rb_testcase(@testcase)} Evaluation #{Rainbow('done').color(COLOR_EVALUATION_DONE)}"
    return EngineResponse::Result.success(result_description: "Evaluation completed successfully")
  end

  def library_evaluator(envelope, host = LegacyHost.config)
    CafeJudge::Evaluator.new(envelope: envelope, host: host, workspace: library_workspace(@testcase),
                             box_id: @box_id, log: method(:judge_log), network_gate: LegacyHost::NetworkGate)
  end

  def prepare_executable
    @mybin_path = @bin_path + @box_id.to_s
    @mybin_path.mkpath

    # download each compiled files
    @sub.compiled_files.each do |attachment|
      filename = @mybin_path + attachment.filename.to_s

      # download from server
      url = Rails.configuration.worker[:hosts][:web]+worker_get_compiled_submission_path(@sub, attachment.id)
      begin
        download_from_web(url, filename, download_type: 'executable', chmod_mode: 'a+x')
      rescue Net::HTTPExceptions => he
        raise GraderError.new("Error download compiled file \"#{he}\"", submission_id: @sub.id)
      end
      FileUtils.chmod('a+x', filename)
    end
  end


  # return appropriate evaluator class for the submission
  def self.get_evaluator(submission)
    # TODO: should return appropriate compiler class
    return self
  end
end
