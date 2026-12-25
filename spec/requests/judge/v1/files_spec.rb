require "swagger_helper"

RSpec.describe "Judge API files", type: :request, openapi_spec: "judge/v1.yaml" do
  fixtures :users, :roles, :grader_configurations, :sites

  let(:worker_and_token) { judge_worker_with_token('files1') }
  let(:token) { worker_and_token[1] }
  let(:Authorization) { "Bearer #{token}" }
  let(:'X-Judge-Protocol') { '1' }
  let(:'X-Judge-Agent') { 'spec/0' }
  let(:content) { "ab\x00\xFFcd".b }
  let(:blob) { ActiveStorage::Blob.create_and_upload!(io: StringIO.new(content), filename: 'f.bin') }
  let(:sha256) { BlobDigest.sha256_for(blob) }

  path "/judge/v1/files/{sha256}" do
    get "A file by its SHA-256" do
      tags "Files"
      produces "application/octet-stream", "application/json"
      security [bearer: []]
      parameter "$ref" => "#/components/parameters/JudgeProtocol"
      parameter "$ref" => "#/components/parameters/JudgeAgent"
      parameter name: :sha256, in: :path, type: :string, description: "64 lowercase hex characters"

      response "200", "the bytes" do
        # no schema: the body is raw bytes, which a JSON-schema validator cannot read

        it "is byte-identical with the file and carries its length" do |example|
          sha256
          submit_request(example.metadata)
          assert_response_matches_metadata(example.metadata)
          expect(response.body.b).to eq(content)
          expect(response.headers['Content-Length'].to_i).to eq(content.bytesize)
          expect(response.media_type).to eq('application/octet-stream')
        end
      end

      response "410", "no file holds this hash any more" do
        schema "$ref" => "#/components/schemas/Error"

        context "a hash nobody holds" do
          let(:sha256) { 'f' * 64 }
          run_test! { |response| expect(JSON.parse(response.body)).to eq("error" => "gone") }
        end

        context "a purged blob" do
          it "answers 410" do |example|
            sha256
            blob.purge
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
          end
        end

        context "a blob whose file is missing from storage" do
          it "answers 410" do |example|
            sha256
            File.delete(ActiveStorage::Blob.service.path_for(blob.key)) if ActiveStorage::Blob.service.respond_to?(:path_for)
            submit_request(example.metadata)
            assert_response_matches_metadata(example.metadata)
          end
        end
      end

      response "404", "not a SHA-256" do
        schema "$ref" => "#/components/schemas/Error"
        let(:sha256) { 'abc' }
        run_test!
      end

      response "401", "no token" do
        schema "$ref" => "#/components/schemas/Error"
        let(:Authorization) { nil }
        let(:sha256) { 'f' * 64 }
        run_test!
      end
    end
  end
end
