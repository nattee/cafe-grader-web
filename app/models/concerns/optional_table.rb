# A table that a judge-pool migration adds. A legacy judge host may run this
# code before its web host has migrated, so code that names the table asks
# `table_present?` first.
#
# One rule for every such table: a yes is remembered for the life of the
# process (a host that migrates later starts using the table without a
# restart); a no is asked again on the next call, and a failed lookup counts
# as no. Code on the legacy path therefore asks Job.pool_schema? first, which
# is remembered either way, so an unmigrated host pays no lookup per job.
module OptionalTable
  extend ActiveSupport::Concern

  class_methods do
    def table_present?
      return true if @table_present
      @table_present = connection.data_source_exists?(table_name)
    rescue StandardError => e
      Rails.logger.warn("[#{name}] table lookup failed: #{e.class}")
      false
    end
  end
end
