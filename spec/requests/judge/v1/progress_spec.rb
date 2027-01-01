require "swagger_helper"
require Rails.root.join("test/support/judge_pool_helpers").to_s

RSpec.describe "Judge API progress", type: :request, openapi_spec: "judge/v1.yaml" do
  include JudgePoolHelpers
  include ActiveSupport::Testing::TimeHelpers
  fixtures(*Dir[Rails.root.join("test/fixtures/*.yml")].map { |f| File.basename(f, ".yml").to_sym })

  let(:worker_and_token) { judge_worker_with_token('pr1') }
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
  let(:events) { [{ seq: 1, type: "note", text: "cache miss" }] }
  let(:body) { { lease: lease, events: events } }

  before { Judge::V1::BaseController::RATE_STORE.clear }

  path "/judge/v1/jobs/{id}/progress" do
    post "A worker reports compile and testcase results of a job it holds" do
      tags "Progress"
      consumes "application/json"
      produces "application/json"
      security [bearer: []]
      parameter "$ref" => "#/components/parameters/JudgeProtocol"
      parameter "$ref" => "#/components/parameters/JudgeAgent"
      parameter name: :id, in: :path, type: :integer
      parameter name: :body, in: :body, schema: { "$ref" => "#/components/schemas/ProgressRequest" }

      response "200", "the events are stored (a repeat is skipped) and the lease is extended" do
        schema "$ref" => "#/components/schemas/Ok"

        it "stores a note once, however often it is sent" do |example|
          2.times { post "/judge/v1/jobs/#{id}/progress", params: body.to_json, headers: judge_headers(token).merge("Content-Type" => "application/json") }
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          expect(JSON.parse(response.body)).to eq("ok" => true)
          expect(JudgeJobEvent.where(job_id: id, event_type: "note").count).to eq(1)
        end
      end

      response "200", "the events are stored (a repeat is skipped) and the lease is extended" do
        schema "$ref" => "#/components/schemas/Ok"

        context "a compile result, a run start and a testcase" do
          let(:events) do
            tc = job.envelope.dig("dataset", "testcases", 0, "id")
            [{ seq: 1, type: "compiled", ok: true, compiler_message: "", elapsed_ms: 5 },
             { seq: 2, type: "run_started" },
             { seq: 3, type: "testcase", testcase_id: tc, result: "correct", time_ms: 3, memory_kb: 100, score: 1 }]
          end
          it "writes today's fields" do |example|
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            expect(Submission.find(job.arg).status).to eq("compilation_success")
            expect(Evaluation.where(submission_id: job.arg).count).to eq(1)
          end
        end
      end

      response "409", "the lease is not held (another worker, another attempt, the ceiling passed, a newer generation)" do
        schema "$ref" => "#/components/schemas/Error"
        let(:lease) { "x" * 32 }
        before { job }
        run_test! do
          expect(JSON.parse(response.body)).to eq("error" => "lost")
          expect(JudgeJobEvent.where(job_id: id, event_type: "note")).to be_empty
        end
      end

      response "422", "the events are malformed or name a testcase outside the snapshot, or the attempt would store more than (testcases x 3 + 100) events" do
        schema "$ref" => "#/components/schemas/Invalid"
        let(:events) { [{ seq: 1, type: "testcase", testcase_id: 0, result: "correct" }] }
        run_test! do
          reply = JSON.parse(response.body)
          expect(reply["details"]).to be_a(Array)
          expect(reply["details"]).not_to be_empty
        end
      end

      response "422", "the events are malformed or name a testcase outside the snapshot, or the attempt would store more than (testcases x 3 + 100) events" do
        schema "$ref" => "#/components/schemas/Invalid"
        let(:cap) { job.envelope.dig("dataset", "testcases").size * 3 + 100 }
        let(:events) { Array.new(cap) { |i| { seq: i + 1, type: "note", text: "n" } } } # with the server's `claimed`: one too many

        it "refuses the request past the cap and stores none of it" do |example|
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          expect(JSON.parse(response.body)["error"]).to eq("too many events for this attempt: at most #{cap}")
          expect(JudgeJobEvent.where(job_id: id, event_type: "note")).to be_empty
        end
      end

      response "413", "the body is over 2 MB (refused before it is read)" do
        schema "$ref" => "#/components/schemas/TooLarge"
        let(:events) { [{ seq: 1, type: "note", text: "x" * (Judge::V1::BaseController::MAX_BODY_BYTES + 1) }] }
        run_test! do
          expect(JSON.parse(response.body)).to eq("error" => "request body too large", "limit_bytes" => Judge::V1::BaseController::MAX_BODY_BYTES)
          expect(JudgeJobEvent.where(job_id: id, event_type: "note")).to be_empty
        end
      end

      response "429", "more than 200 progress requests of one worker in a second" do
        schema "$ref" => "#/components/schemas/Error"

        it "refuses the 201st within one second" do |example|
          travel_to(Time.current.change(usec: 0) + 0.1.seconds) do
            headers = judge_headers(token).merge("Content-Type" => "application/json")
            Judge::V1::JobsController::PROGRESS_PER_SECOND.times do
              post "/judge/v1/jobs/#{id}/progress", params: body.to_json, headers: headers # the same note: stored once
              expect(response).to have_http_status(:ok)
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

      response "503", "the server's database has no pool schema yet" do
        schema "$ref" => "#/components/schemas/Error"
        before { allow(Job).to receive(:pool_schema?).and_return(false) }
        let(:id) { 1 }
        run_test!
      end
    end
  end
end
