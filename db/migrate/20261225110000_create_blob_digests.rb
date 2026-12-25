class CreateBlobDigests < ActiveRecord::Migration[8.0]
  def change
    create_table :blob_digests, charset: 'utf8mb4', collation: 'utf8mb4_0900_ai_ci' do |t|
      t.bigint :blob_id, null: false
      t.string :sha256, limit: 64, null: false
      t.bigint :byte_size, null: false
      t.timestamps
    end
    add_index :blob_digests, :blob_id, unique: true
    add_index :blob_digests, :sha256
    add_foreign_key :blob_digests, :active_storage_blobs, column: :blob_id, on_delete: :cascade
  end
end
