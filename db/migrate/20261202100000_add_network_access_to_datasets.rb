class AddNetworkAccessToDatasets < ActiveRecord::Migration[8.0]
  def change
    add_column :datasets, :network_access, :boolean, null: false, default: false
  end
end
