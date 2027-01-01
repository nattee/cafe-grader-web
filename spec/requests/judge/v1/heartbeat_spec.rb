require "swagger_helper"
require Rails.root.join("test/support/judge_pool_helpers").to_s

RSpec.describe "Judge API heartbeat", type: :request, openapi_spec: "judge/v1.yaml" do
  include JudgePoolHelpers
  include ActiveSupport::Testing::TimeHelpers
  fixtures(*Dir[Rails.root.join("test/fixtures/*.yml")].map { |f| File.basename(f, ".yml").to_sym })

  let(:worker_and_token) { judge_worker_with_token('hb1') }
  let(:worker) { worker_and_token[0] }
  let(:token) { worker_and_token[1] }
  let(:Authorization) { "Bearer #{token}" }
  let(:'X-Judge-Protocol') { '1' }
  let(:'X-Judge-Agent') { 'spec/0' }
  let(:beat) { { capabilities: %w[cpp python], runners_total: 4, runners_busy: 1, disk_free_mb: 5000, auto_paused: nil, jobs: [] } }

  before { Judge::V1::BaseController::RATE_STORE.clear }

  path "/judge/v1/heartbeat" do
    post "A worker reports itself and receives its policy" do
      tags "Heartbeat"
      consumes "application/json"
      produces "application/json"
      security [bearer: []]
      parameter "$ref" => "#/components/parameters/JudgeProtocol"
      parameter "$ref" => "#/components/parameters/JudgeAgent"
      parameter name: :body, in: :body, schema: {
        type: :object,
        properties: {
          capabilities: { type: :array, items: { type: :string } },
          runners_total: { type: :integer },
          runners_busy: { type: :integer },
          disk_free_mb: { type: :integer },
          auto_paused: { type: :object, nullable: true, properties: { reason: { type: :string } } },
          jobs: { type: :array, description: "The {job_id, lease} pairs the worker holds; pairs beyond the 256th are ignored", items: { type: :object, properties: { job_id: { type: :integer }, lease: { type: :string } } } }
        }
      }
      let(:body) { beat }

      response "200", "the worker's policy" do
        schema "$ref" => "#/components/schemas/Policy"

        it "records the beat and answers with the eight policy keys, writing no audit row" do |example|
          worker
          expect { submit_request(example.metadata) }.not_to change(AuditLog, :count)
          assert_response_matches_metadata(example.metadata)
          expect(JSON.parse(response.body).keys).to match_array(%w[paused pause_reason max_concurrency max_runners_per_job allowed_kinds lease_seconds poll_ms lost])
          worker.reload
          expect(worker.last_heartbeat).to be_within(5.seconds).of(Time.current)
          expect(worker.capabilities).to eq(%w[cpp python])
          expect([worker.runners_total, worker.runners_busy, worker.disk_free_mb]).to eq([4, 1, 5000])
          expect([worker.protocol_version, worker.agent_version]).to eq([1, 'spec/0'])
        end
      end

      response "200", "the worker's policy" do
        schema "$ref" => "#/components/schemas/Policy"
        let(:body) { beat.merge(auto_paused: { reason: 'disk_full' }) }

        it "sets and clears auto_paused_at, leaving the manual flag alone" do |example|
          worker
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          expect(JSON.parse(response.body)).to include("paused" => true, "pause_reason" => "disk_full")
          worker.reload
          expect(worker.auto_paused_at).to be_present
          expect(worker.auto_pause_reason).to eq('disk_full')
          expect(worker.paused).to be false
          first = worker.auto_paused_at

          post "/judge/v1/heartbeat", params: body.to_json, headers: judge_headers(token).merge('Content-Type' => 'application/json')
          expect(worker.reload.auto_paused_at).to eq(first)

          post "/judge/v1/heartbeat", params: beat.to_json, headers: judge_headers(token).merge('Content-Type' => 'application/json')
          worker.reload
          expect(worker.auto_paused_at).to be_nil
          expect(worker.auto_pause_reason).to be_nil
          expect(worker.paused).to be false
        end
      end

      response "200", "the worker's policy" do
        schema "$ref" => "#/components/schemas/Policy"
        before { worker.update_columns(paused: true, pause_reason: 'maintenance') }

        it "replies paused with the reason" do |example|
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          expect(JSON.parse(response.body)).to include("paused" => true, "pause_reason" => "maintenance")
        end
      end

      response "401", "no, unknown or revoked token" do
        schema "$ref" => "#/components/schemas/Error"

        context "without a header" do
          let(:Authorization) { nil }
          run_test! { |response| expect(JSON.parse(response.body)).to eq("error" => "unknown or revoked token") }
        end

        context "with an unknown token" do
          let(:Authorization) { "Bearer cjw_999999_#{'a' * 43}" }
          it "answers 401 and creates no row" do |example|
            expect { submit_request(example.metadata) }.not_to change(JudgeWorker, :count)
            assert_response_matches_metadata(example.metadata)
          end
        end

        context "with a revoked worker" do
          it "answers 401 and does not record the beat" do |example|
            worker.revoke!
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            expect(worker.reload.last_heartbeat).to be_nil
          end
        end
      end

      response "503", "the server's database has no pool schema yet" do
        schema "$ref" => "#/components/schemas/Error"
        before { allow(Job).to receive(:pool_schema?).and_return(false) }
        run_test!
      end

      response "413", "the body is over 2 MB (refused before it is read)" do
        schema "$ref" => "#/components/schemas/TooLarge"
        let(:body) { beat.merge(capabilities: ["x" * (Judge::V1::BaseController::MAX_BODY_BYTES + 1)]) }
        run_test! do
          expect(JSON.parse(response.body)).to eq("error" => "request body too large", "limit_bytes" => Judge::V1::BaseController::MAX_BODY_BYTES)
          expect(worker.reload.last_heartbeat).to be_nil
        end
      end

      response "429", "more than 5 heartbeats in a second" do
        schema "$ref" => "#/components/schemas/Error"

        it "refuses the 6th within one second" do |example|
          travel_to(Time.current.change(usec: 0) + 0.1.seconds) do
            Judge::V1::HeartbeatsController::RATE_PER_SECOND.times do
              post "/judge/v1/heartbeat", params: beat.to_json, headers: judge_headers(token).merge("Content-Type" => "application/json")
              expect(response).to have_http_status(:ok)
            end
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
            expect(JSON.parse(response.body)).to eq("error" => "too many requests")
          end
        end
      end

      response "426", "the protocol version is not supported" do
        schema "$ref" => "#/components/schemas/UnsupportedProtocol"

        context "version 2" do
          let(:'X-Judge-Protocol') { '2' }
          run_test! { |response| expect(JSON.parse(response.body)["supported"]).to eq("min" => 1, "max" => 1) }
        end

        context "header missing" do
          let(:'X-Judge-Protocol') { nil }
          run_test! { |response| expect(JSON.parse(response.body)["supported"]).to eq("min" => 1, "max" => 1) }
        end
      end
    end
  end

  describe "the leases of the jobs a worker reports" do
    let(:worker_and_token) { judge_worker_with_token('hb3') }
    let(:worker) { worker_and_token[0] }
    let(:token) { worker_and_token[1] }

    def beat!(jobs)
      post "/judge/v1/heartbeat", params: { jobs: jobs }.to_json, headers: judge_headers(token).merge('Content-Type' => 'application/json')
      JSON.parse(response.body)
    end

    def leased_job(holder: worker, lease_token: 'tok-current')
      sub, ds = poolable_submission
      job = Job.add_grade_job(sub, ds, 0, envelope: JudgePool::EnvelopeStore.build(sub, ds, priority: 0))
      sub.update_columns(current_job_id: job.id)
      job.update_columns(status: Job.statuses[:process], judge_worker_id: holder.id, lease_token: lease_token,
                         lease_expires_at: 10.seconds.from_now, deadline_at: 10.minutes.from_now)
      job
    end

    it "renews a current pair and does not list it as lost" do
      job = leased_job
      reply = beat!([{ job_id: job.id, lease: 'tok-current' }])
      expect(reply["lost"]).to eq([])
      expect(job.reload.lease_expires_at).to be_within(2.seconds).of(Time.current + 120)
    end

    it "lists an old token, another worker's job and an unknown id as lost, and renews none of them" do
      other, _ = judge_worker_with_token('hb4')
      mine = leased_job
      theirs = leased_job(holder: other)
      stamp = [mine, theirs].map { |j| j.reload.lease_expires_at }
      reply = beat!([{ job_id: mine.id, lease: 'tok-old' }, { job_id: theirs.id, lease: 'tok-current' }, { job_id: 999_999_999, lease: 'x' }])
      expect(reply["lost"]).to match_array([mine.id, theirs.id, 999_999_999])
      expect([mine, theirs].map { |j| j.reload.lease_expires_at }).to eq(stamp)
    end

    it "treats a pair after the ceiling, or of a superseded job, as lost" do
      late = leased_job
      late.update_columns(deadline_at: 1.second.ago)
      old = leased_job
      old.update_columns(status: Job.statuses[:error])
      before = [late, old].map { |j| Job.find(j.id).attributes }
      reply = beat!([{ job_id: late.id, lease: 'tok-current' }, { job_id: old.id, lease: 'tok-current' }])
      expect(reply["lost"]).to match_array([late.id, old.id])
      expect([late, old].map { |j| Job.find(j.id).attributes }).to eq(before)
    end

    it "does not list an id as lost when another pair for it was renewed" do
      job = leased_job
      reply = beat!([{ job_id: job.id, lease: 'tok-old' }, { job_id: job.id, lease: 'tok-current' }])
      expect(reply["lost"]).to eq([])
      reply = beat!([{ job_id: job.id, lease: 'tok-current' }, { job_id: job.id, lease: 'tok-old' }])
      expect(reply["lost"]).to eq([])
    end

    it "leaves a pair whose row is locked by someone else right now out of both lists" do
      busy = leased_job
      gone = 999_999_999
      before = Job.find(busy.id).attributes
      # the SKIP LOCKED lookup finds nothing, as when another connection holds the row
      allow(Job).to receive(:lock).with('FOR UPDATE SKIP LOCKED').and_return(Job.none)
      reply = beat!([{ job_id: busy.id, lease: 'tok-current' }, { job_id: gone, lease: 'x' }])
      expect(reply["lost"]).to eq([gone]) # the unknown id is still lost, the busy row is neither
      expect(Job.find(busy.id).attributes).to eq(before)
    end

    it "answers the policy, not a 500, when a row lock times out" do
      job = leased_job
      allow(Job).to receive(:lock).with('FOR UPDATE SKIP LOCKED').and_raise(ActiveRecord::LockWaitTimeout)
      reply = beat!([{ job_id: job.id, lease: 'tok-current' }])
      expect(response).to have_http_status(:ok)
      expect(reply["lost"]).to eq([])
    end

    it "drops pairs it cannot read and does not fail" do
      reply = beat!([1, "x", { job_id: "abc" }, { job_id: { a: 1 } }, { lease: 'x' }])
      expect(response).to have_http_status(:ok)
      expect(reply["lost"]).to eq([])
    end
  end

  describe "values a worker reports about itself" do
    def beat!(body, token)
      post "/judge/v1/heartbeat", params: body.to_json, headers: judge_headers(token).merge('Content-Type' => 'application/json')
    end

    let(:worker_and_token) { judge_worker_with_token('hb2') }
    let(:worker) { worker_and_token[0] }
    let(:token) { worker_and_token[1] }

    it "drops oversized, negative and non-decimal integers" do
      beat!({ runners_total: 99_999_999_999, runners_busy: -1, disk_free_mb: "0x10" }, token)
      expect(response).to have_http_status(:ok)
      worker.reload
      expect([worker.runners_total, worker.runners_busy, worker.disk_free_mb]).to eq([nil, nil, nil])
      beat!({ runners_total: "12", runners_busy: 3 }, token)
      worker.reload
      expect([worker.runners_total, worker.runners_busy]).to eq([12, 3])
    end

    it "bounds capabilities to 64 entries of 64 characters" do
      beat!({ capabilities: Array.new(200) { "c" * 500 } }, token)
      expect(response).to have_http_status(:ok)
      caps = worker.reload.capabilities
      expect(caps.size).to eq(64)
      expect(caps.map(&:size).uniq).to eq([64])
    end

    it "stores [] for capabilities that are not an array and drops non-scalar entries" do
      beat!({ capabilities: { a: 1 } }, token)
      expect(worker.reload.capabilities).to eq([])
      beat!({ capabilities: ["cpp", { x: 1 }, 7, nil] }, token)
      expect(worker.reload.capabilities).to eq(%w[cpp 7])
    end

    it "stores nil for a hash where a string is expected" do
      beat!({ auto_paused: { reason: { x: 1 } } }, token)
      expect(response).to have_http_status(:ok)
      expect(worker.reload.auto_pause_reason).to be_nil
      expect(worker.auto_paused_at).to be_present
    end

    it "treats a JSON array body as an empty report" do
      beat!([1, 2, 3], token)
      expect(response).to have_http_status(:ok)
      worker.reload
      expect(worker.capabilities).to eq([])
      expect(worker.last_heartbeat).to be_present
    end

    it "accepts the scheme in any case" do
      post "/judge/v1/heartbeat", params: "{}", headers: judge_headers(token).merge('Authorization' => "bearer #{token}", 'Content-Type' => 'application/json')
      expect(response).to have_http_status(:ok)
    end

    it "sets no cookie and leaves updated_at alone" do
      beat!({}, token)
      expect(response.headers['Set-Cookie']).to be_nil
      stamp = worker.reload.updated_at
      beat!({ runners_total: 2 }, token)
      expect(response.headers['Set-Cookie']).to be_nil
      expect(worker.reload.updated_at).to eq(stamp)
    end
  end
end
