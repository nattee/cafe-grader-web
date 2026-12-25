require "swagger_helper"
require Rails.root.join("test/support/judge_pool_helpers").to_s

RSpec.describe "Judge API claim", type: :request, openapi_spec: "judge/v1.yaml" do
  include JudgePoolHelpers
  include ActiveSupport::Testing::TimeHelpers
  fixtures(*Dir[Rails.root.join("test/fixtures/*.yml")].map { |f| File.basename(f, ".yml").to_sym })

  let(:worker_and_token) { judge_worker_with_token('cl1') }
  let(:worker) { worker_and_token[0] }
  let(:token) { worker_and_token[1] }
  let(:Authorization) { "Bearer #{token}" }
  let(:'X-Judge-Protocol') { '1' }
  let(:'X-Judge-Agent') { 'spec/0' }
  let(:claim_body) { { max: 1, capabilities: %w[lang:cpp], lanes: { compile_idle: 1, run_idle: 1 } } }
  let(:body) { claim_body }

  before { Judge::V1::ClaimsController::RATE_STORE.clear }

  def waiting_job(requires: ['lang:cpp'])
    sub, ds = poolable_submission
    env = JudgePool::EnvelopeStore.build(sub, ds, priority: 0)
    env['job']['requires'] = requires
    job = Job.add_grade_job(sub, ds, 0, envelope: env)
    sub.update_columns(current_job_id: job.id)
    job
  end

  path "/judge/v1/claim" do
    post "A worker takes up to max waiting grade jobs" do
      tags "Claim"
      consumes "application/json"
      produces "application/json"
      security [bearer: []]
      parameter "$ref" => "#/components/parameters/JudgeProtocol"
      parameter "$ref" => "#/components/parameters/JudgeAgent"
      parameter name: :body, in: :body, schema: {
        type: :object,
        properties: {
          max: { type: :integer },
          capabilities: { type: :array, items: { type: :string } },
          lanes: { type: :object, description: "accepted, not used by the server",
                   properties: { compile_idle: { type: :integer }, run_idle: { type: :integer } } }
        }
      }

      response "200", "the claimed jobs" do
        schema "$ref" => "#/components/schemas/ClaimReply"

        it "returns a valid envelope carrying the attempt, the lease and the server" do |example|
          job = waiting_job
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          reply = JSON.parse(response.body)
          expect(reply["retry_after_ms"]).to eq(0)
          env = reply["jobs"].first
          expect { CafeJudge::Envelope.validate!(env, files: true) }.not_to raise_error
          job.reload
          expect(env["job"]["id"]).to eq(job.id)
          expect(env["job"]["attempt"]).to eq(1)
          expect(env["job"]["lease"]["token"]).to eq(job.lease_token)
          expect(Time.iso8601(env["job"]["lease"]["expires_at"])).to be_within(1.second).of(job.lease_expires_at)
          expect(env["server"]["base_url"]).to eq("http://www.example.com")
          expect(env["server"]["name"]).to eq("www.example.com")
          expect(job.envelope["job"]).not_to have_key("lease") # the stored envelope is untouched
          expect(job.status).to eq("process")
          expect(job.judge_worker_id).to eq(worker.id)
        end
      end

      response "200", "the claimed jobs" do
        schema "$ref" => "#/components/schemas/ClaimReply"

        it "answers an empty list and 200 ms to wait" do |example|
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          expect(JSON.parse(response.body)).to eq("jobs" => [], "retry_after_ms" => 200)
        end
      end

      response "200", "the claimed jobs" do
        schema "$ref" => "#/components/schemas/ClaimReply"

        context "a bad max" do
          let(:body) { { max: "lots", capabilities: { a: 1 }, lanes: "x" } }
          it "takes nothing" do |example|
            job = waiting_job(requires: [])
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            expect(JSON.parse(response.body)["jobs"]).to eq([])
            expect(job.reload.status).to eq("wait")
          end
        end

        context "a huge max" do
          let(:body) { claim_body.merge(max: 99_999) }
          it "is cut to what the claim allows" do |example|
            waiting_job
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            expect(JSON.parse(response.body)["jobs"].size).to eq(1)
          end
        end
      end

      response "503", "the server's database has no pool schema yet" do
        schema "$ref" => "#/components/schemas/Error"
        before { allow(Job).to receive(:pool_schema?).and_return(false) }
        run_test!
      end

      response "401", "no, unknown or revoked token" do
        schema "$ref" => "#/components/schemas/Error"
        let(:Authorization) { nil }
        run_test!
      end

      response "426", "the protocol version is not supported" do
        schema "$ref" => "#/components/schemas/UnsupportedProtocol"
        let(:'X-Judge-Protocol') { '2' }
        run_test!
      end

      response "413", "the body is over 2 MB (refused before it is read)" do
        schema "$ref" => "#/components/schemas/TooLarge"
        let(:body) { claim_body.merge(capabilities: ["x" * (Judge::V1::BaseController::MAX_BODY_BYTES + 1)]) }
        run_test! do
          expect(JSON.parse(response.body)).to eq("error" => "request body too large", "limit_bytes" => Judge::V1::BaseController::MAX_BODY_BYTES)
        end
      end

      response "429", "more than 20 claims in a second" do
        schema "$ref" => "#/components/schemas/Error"

        it "refuses the 21st within one second" do |example|
          travel_to(Time.current.change(usec: 0) + 0.1.seconds) do
            20.times do
              post "/judge/v1/claim", params: claim_body.to_json, headers: judge_headers(token).merge("Content-Type" => "application/json")
              expect(response).to have_http_status(:ok)
            end
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            expect(JSON.parse(response.body)).to eq("error" => "too many claims")
          end
        end
      end
    end
  end
end
