require "swagger_helper"
require Rails.root.join("test/support/judge_pool_helpers").to_s

RSpec.describe "Judge API release", type: :request, openapi_spec: "judge/v1.yaml" do
  include JudgePoolHelpers
  fixtures(*Dir[Rails.root.join("test/fixtures/*.yml")].map { |f| File.basename(f, ".yml").to_sym })

  let(:worker_and_token) { judge_worker_with_token('rl1') }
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
  let(:body) { { lease: lease } }

  path "/judge/v1/jobs/{id}/release" do
    post "A worker gives a job back unprocessed (drain, policy change)" do
      tags "Release"
      description "The job returns to wait without using up an attempt and without excluding the worker. If the database deadlocks or times out on the row lock the server answers 503 with Retry-After: 1 and has written nothing: send the same request again."
      consumes "application/json"
      produces "application/json"
      security [bearer: []]
      parameter "$ref" => "#/components/parameters/JudgeProtocol"
      parameter "$ref" => "#/components/parameters/JudgeAgent"
      parameter name: :id, in: :path, type: :integer
      parameter name: :body, in: :body, schema: { "$ref" => "#/components/schemas/ReleaseRequest" }

      response "200", "the job is back in the queue, unspent and clean" do
        schema "$ref" => "#/components/schemas/Ok"
        run_test! do
          expect(JSON.parse(response.body)).to eq("ok" => true)
          expect(job.reload.status).to eq("wait")
          expect(job.spent_attempts).to eq(0)
          expect(JudgeJobEvent.where(job_id: id, event_type: "released").count).to eq(1)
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

      response "413", "the body is over 2 MB (refused before it is read)" do
        schema "$ref" => "#/components/schemas/TooLarge"
        let(:lease) { "x" * (Judge::V1::BaseController::MAX_BODY_BYTES + 1) }
        run_test! do
          expect(JSON.parse(response.body)).to eq("error" => "request body too large", "limit_bytes" => Judge::V1::BaseController::MAX_BODY_BYTES)
          expect(job.reload.process?).to be true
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
          allow_any_instance_of(JudgePool::Release).to receive(:call).and_raise(ActiveRecord::LockWaitTimeout)
        end
        run_test! do
          expect(response.headers["Retry-After"]).to eq("1")
        end
      end
    end
  end
end
