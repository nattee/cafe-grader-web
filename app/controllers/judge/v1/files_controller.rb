class Judge::V1::FilesController < Judge::V1::BaseController
  def show
    sha = params[:sha256].to_s
    return render(json: { error: 'not found' }, status: :not_found) unless BlobDigest::SHA256_FORMAT.match?(sha)

    blob = BlobDigest.blob_for(sha)
    return render(json: { error: 'gone' }, status: :gone) if blob.nil?

    service = blob.service
    if service.respond_to?(:path_for)
      path = service.path_for(blob.key)
      raise ActiveStorage::FileNotFoundError unless File.file?(path)
      send_file path, type: 'application/octet-stream', disposition: 'attachment', filename: sha
    else
      send_data blob.download, type: 'application/octet-stream', disposition: 'attachment', filename: sha
    end
  rescue ActiveStorage::FileNotFoundError, ActionController::MissingFile
    render json: { error: 'gone' }, status: :gone
  end
end
