require "swagger_helper"
require Rails.root.join("test/support/judge_pool_helpers").to_s

RSpec.describe "Judge API complete", type: :request, openapi_spec: "judge/v1.yaml" do
  include JudgePoolHelpers
  include ActiveSupport::Testing::TimeHelpers
  fixtures(*Dir[Rails.root.join("test/fixtures/*.yml")].map { |f| File.basename(f, ".yml").to_sym })

  let(:worker_and_token) { judge_worker_with_token('cp1') }
  let(:worker) { worker_and_token[0] }
  let(:token) { worker_and_token[1] }
  let(:Authorization) { "Bearer #{token}" }
  let(:'X-Judge-Protocol') { '1' }
  let(:'X-Judge-Agent') { 'spec/0' }
  let(:job) do
    sub, ds = poolable_submission
    Evaluation.where(submission_id: sub.id).delete_all
    env = JudgePool::EnvelopeStore.build(sub, ds, priority: 0)
    env['job']['requires'] = ['lang:cpp']
    j = Job.add_grade_job(sub, ds, 0, envelope: env)
    sub.update_columns(current_job_id: j.id)
    worker.update_columns(capabilities: %w[lang:cpp])
    JudgePool::Claim.new(worker, max: 1, capabilities: %w[lang:cpp]).call.first
  end
  let(:id) { job.id }
  let(:lease) { job.lease_token }
  let(:body) { { lease: lease, outcome: 'done' } }

  before { Judge::V1::BaseController::RATE_STORE.clear }

  # compiled ok and a result for the first `upto` testcases of the snapshot
  def run_job(upto: nil)
    ids = job.envelope.dig("dataset", "testcases").map { |t| t["id"] }
    ids = ids.first(upto) if upto
    events = [{ seq: 1, type: "compiled", ok: true, compiler_message: "" }]
    ids.each_with_index { |tc, i| events << { seq: 2 + i, type: "testcase", testcase_id: tc, result: "correct", time_ms: 3, memory_kb: 100, score: 1 } }
    JudgePool::Progress.new(job.id, worker: worker, token: job.lease_token, events: events).call
  end

  path "/judge/v1/jobs/{id}/complete" do
    post "A worker ends a job it holds: the result, or the failure report" do
      tags "Complete"
      description "Idempotent: a repeat with the lease of the attempt that already completed the job, with the same outcome, is a 200 that changes nothing. The score is computed on the server; the worker never sends points. If the database deadlocks or times out on the row lock the server answers 503 with Retry-After: 1 and has written nothing: send the same request again."
      consumes "application/json"
      produces "application/json"
      security [bearer: []]
      parameter "$ref" => "#/components/parameters/JudgeProtocol"
      parameter "$ref" => "#/components/parameters/JudgeAgent"
      parameter name: :id, in: :path, type: :integer
      parameter name: :body, in: :body, schema: { "$ref" => "#/components/schemas/CompleteRequest" }

      response "200", "the job is ended (a repeat is a no-op)" do
        schema "$ref" => "#/components/schemas/CompleteOk"
        before { run_job }
        let(:body) { { lease: lease, outcome: 'done', max_runtime_ms: 5, peak_memory_kb: 100 } }

        it "scores from the snapshot, and a repeat changes nothing" do |example|
          2.times { post "/judge/v1/jobs/#{id}/complete", params: body.to_json, headers: judge_headers(token).merge("Content-Type" => "application/json") }
          expect(response).to have_http_status(:ok)
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          expect(JSON.parse(response.body)).to eq("ok" => true)
          expect(Submission.find(job.arg).points).to eq(100)
          expect(JudgeJobEvent.where(job_id: id, event_type: "completed").count).to eq(1)
        end
      end

      response "200", "the job is ended (a repeat is a no-op)" do
        schema "$ref" => "#/components/schemas/CompleteOk"
        let(:body) { { lease: lease, outcome: 'infrastructure_error', failure: { class: 'disk_full', phase: 'fetch', message: 'ENOSPC' } } }

        it "returns the job unspent for a worker fault" do |example|
          job
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          expect(JSON.parse(response.body)).to eq("ok" => true, "transition" => "T10")
          expect(job.reload.status).to eq("wait")
          expect(job.spent_attempts).to eq(0)
        end
      end

      response "409", "the lease is not held (another worker, another attempt, the ceiling passed, a newer generation)" do
        schema "$ref" => "#/components/schemas/Error"
        let(:lease) { "x" * 32 }
        before { job }
        run_test! do
          expect(JSON.parse(response.body)).to eq("error" => "lost")
          expect(job.reload.status).to eq("process")
        end
      end

      response "422", "the body is malformed or its failure class or phase is unknown (Invalid), or done with a snapshot testcase that has no result (ResultsMissing: the missing ids, at most 100, nothing changed)" do
        schema oneOf: [{ "$ref" => "#/components/schemas/Invalid" }, { "$ref" => "#/components/schemas/ResultsMissing" }]

        context "an unknown failure class" do
          let(:body) { { lease: lease, outcome: 'infrastructure_error', failure: { class: 'nope', phase: 'run' } } }
          before { job }
          it "is a validation error and changes nothing" do |example|
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            expect(JSON.parse(response.body)["details"]).not_to be_empty
            expect(job.reload.status).to eq("process")
          end
        end

        context "a testcase without a result" do
          before { run_job(upto: 1) }
          it "lists the missing ids and changes nothing" do |example|
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            reply = JSON.parse(response.body)
            expect(reply["error"]).to eq("results missing")
            expect(reply["missing"]).to eq(job.envelope.dig("dataset", "testcases").map { |t| t["id"] }.drop(1))
            expect(job.reload.status).to eq("process")
          end
        end
      end

      response "413", "the body is over 2 MB (refused before it is read)" do
        schema "$ref" => "#/components/schemas/TooLarge"
        let(:body) { { lease: lease, outcome: "infrastructure_error", failure: { class: "disk_full", phase: "run", message: "x" * (Judge::V1::BaseController::MAX_BODY_BYTES + 1) } } }
        run_test! do
          expect(JSON.parse(response.body)).to eq("error" => "request body too large", "limit_bytes" => Judge::V1::BaseController::MAX_BODY_BYTES)
          expect(job.reload.process?).to be true
        end
      end

      response "429", "more than 100 completes of one worker in a second" do
        schema "$ref" => "#/components/schemas/Error"
        let(:lease) { "x" * 32 }

        it "refuses the 101st within one second" do |example|
          job
          travel_to(Time.current.change(usec: 0) + 0.1.seconds) do
            headers = judge_headers(token).merge("Content-Type" => "application/json")
            Judge::V1::JobsController::COMPLETE_PER_SECOND.times do
              post "/judge/v1/jobs/#{id}/complete", params: body.to_json, headers: headers # a wrong lease: 409, counted all the same
              expect(response).to have_http_status(:conflict)
            end
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            expect(JSON.parse(response.body)).to eq("error" => "too many requests")
          end
        end
      end

      response "404", "no such grade job" do
        schema "$ref" => "#/components/schemas/Error"
        let(:id) { 0 }
        run_test!
      end

      response "401", "no, unknown or revoked token" do
        schema "$ref" => "#/components/schemas/Error"
        let(:Authorization) { nil }
        let(:id) { 1 }
        run_test!
      end

      response "426", "the protocol version is not supported" do
        schema "$ref" => "#/components/schemas/UnsupportedProtocol"
        let(:'X-Judge-Protocol') { '2' }
        let(:id) { 1 }
        run_test!
      end

      response "503", "the database deadlocked or timed out on the row lock (nothing was written; retry after the Retry-After header), or has no pool schema yet" do
        schema "$ref" => "#/components/schemas/Error"
        before do
          job
          allow_any_instance_of(JudgePool::Complete).to receive(:call).and_raise(ActiveRecord::Deadlocked)
        end
        run_test! do
          expect(response.headers["Retry-After"]).to eq("1")
        end
      end
    end
  end
end
