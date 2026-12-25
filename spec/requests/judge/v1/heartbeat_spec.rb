require "swagger_helper"

RSpec.describe "Judge API heartbeat", type: :request, openapi_spec: "judge/v1.yaml" do
  fixtures :users, :roles, :grader_configurations, :sites

  let(:worker_and_token) { judge_worker_with_token('hb1') }
  let(:worker) { worker_and_token[0] }
  let(:token) { worker_and_token[1] }
  let(:Authorization) { "Bearer #{token}" }
  let(:'X-Judge-Protocol') { '1' }
  let(:'X-Judge-Agent') { 'spec/0' }
  let(:beat) { { capabilities: %w[cpp python], runners_total: 4, runners_busy: 1, disk_free_mb: 5000, auto_paused: nil, jobs: [] } }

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
          jobs: { type: :array, items: { type: :object, properties: { job_id: { type: :integer }, lease: { type: :string } } } }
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

      response "200", "auto pause is set on the first beat that reports it and cleared by the first that does not" do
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

      response "200", "a manually paused worker is told so" do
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

  describe "on a database without the pool tables" do
    it "answers 503 instead of raising" do
      allow(Job).to receive(:pool_schema?).and_return(false)
      post "/judge/v1/heartbeat", params: "{}", headers: { 'Authorization' => 'Bearer x', 'X-Judge-Protocol' => '1', 'Content-Type' => 'application/json' }
      expect(response).to have_http_status(:service_unavailable)
    end
  end
end
