class WorkerDataset < ApplicationRecord
  belongs_to :dataset
  # should belong to worker but we don't have the hosts table yet
  # belongs_to :worker

  enum :testcases_status, {created: 0, downloading: 1, ready: 3}, prefix: :ts
  enum :managers_status, {created: 0, downloading: 1, ready: 3}, prefix: :ms

  # This worker's rows of the PostgreSQL datasets (Dataset.with_postgres). With
  # its rows gone, the worker's next job of such a dataset prepares it again
  # (download, PostgreSQL pre-check, initializer): `bin/rails
  # engine:reset_datasets TYPE=postgres`.
  def self.postgres_of_worker(worker_id)
    where(worker_id: worker_id, dataset_id: Dataset.with_postgres.select(:id))
  end
end
