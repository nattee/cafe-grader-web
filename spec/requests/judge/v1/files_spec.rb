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
      produces "application/octet-stream"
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
          expect(response.headers['Set-Cookie']).to be_nil
        end
      end

      response "410", "no file holds this hash any more" do
        produces "application/json"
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

      response "503", "the server's database has no pool schema yet" do
        produces "application/json"
        schema "$ref" => "#/components/schemas/Error"
        let(:sha256) { 'f' * 64 }
        before { allow(Job).to receive(:pool_schema?).and_return(false) }
        run_test!
      end

      response "404", "not a SHA-256" do
        produces "application/json"
        schema "$ref" => "#/components/schemas/Error"
        let(:sha256) { 'abc' }
        run_test!
      end

      response "426", "the protocol version is not supported" do
        produces "application/json"
        schema "$ref" => "#/components/schemas/UnsupportedProtocol"
        let(:'X-Judge-Protocol') { '2' }
        let(:sha256) { 'f' * 64 }
        run_test! { |response| expect(JSON.parse(response.body)["supported"]).to eq("min" => 1, "max" => 1) }
      end

      response "401", "no token" do
        produces "application/json"
        schema "$ref" => "#/components/schemas/Error"
        let(:Authorization) { nil }
        let(:sha256) { 'f' * 64 }
        run_test!
      end
    end
  end

  describe "hash parameter forms" do
    it "answers 404 for an uppercase hash and a hash with a dot" do
      _, token = judge_worker_with_token('files2')
      [('A' * 64), ('f' * 63 + '.')].each do |h|
        get "/judge/v1/files/#{h}", headers: judge_headers(token)
        expect(response).to have_http_status(:not_found)
      end
    end

    it "answers 410 when the file vanishes between the check and the send" do
      _, token = judge_worker_with_token('files3')
      blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('x'), filename: 'x')
      sha = BlobDigest.sha256_for(blob)
      allow_any_instance_of(ActionController::API).to receive(:send_file).and_raise(ActionController::MissingFile)
      get "/judge/v1/files/#{sha}", headers: judge_headers(token)
      expect(response).to have_http_status(:gone)
    end
  end
end
