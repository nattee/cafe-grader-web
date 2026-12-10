# Read-only count of the names in this server's database that
# EnvelopeBuilder's name rule would refuse: testcase code names, dataset
# names and file names (a dataset's main, initializer and attached files, a
# problem's submission file name). Used by `bin/rails engine:namecheck`.
#
#   NameScan.call # => { code: [problem ids], dataset: [...], file: [...] }
#
# Only ids are reported. Attachment names are checked in the form the judge
# host writes them (base + extension of the stored name), as EnvelopeBuilder does.
class NameScan
  KINDS = %i[code dataset file].freeze

  def self.call = new.call

  def call
    found = KINDS.index_with { Set.new }
    Testcase.joins(:dataset).where.not(code_name: [nil, '']).pluck(:code_name, 'datasets.problem_id').each do |name, pid|
      found[:code] << pid if refused?(:code, name)
    end
    Dataset.pluck(:name, :main_filename, :initializer_filename, :problem_id).each do |name, main, init, pid|
      found[:dataset] << pid if name.present? && refused?(:dataset, name)
      found[:file] << pid if [main, init].any? { |file| file.present? && refused?(:file, file) }
    end
    Problem.where.not(submission_filename: [nil, '']).pluck(:submission_filename, :id).each do |name, pid|
      found[:file] << pid if refused?(:file, name)
    end
    attachment_names.each { |name, pid| found[:file] << pid if refused?(:file, name) }
    found.transform_values { |ids| ids.to_a.sort }
  end

  private

  def refused?(kind, name) = EnvelopeBuilder.unusable_name?(kind, name)

  # [name, problem id] of every dataset attachment
  def attachment_names
    ActiveStorage::Attachment.joins(:blob).where(record_type: 'Dataset', name: %w[checker managers initializers data_files])
                             .pluck(:record_id, 'active_storage_blobs.filename')
                             .filter_map do |dataset_id, filename|
      pid = dataset_problem_ids[dataset_id]
      pid && [ActiveStorage::Filename.new(filename).then { |f| f.base + f.extension_with_delimiter }, pid]
    end
  end

  def dataset_problem_ids = @dataset_problem_ids ||= Dataset.pluck(:id, :problem_id).to_h
end
