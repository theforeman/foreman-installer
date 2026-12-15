module PostgresqlIndexMaintenanceHookContextExtension
  BPCHAR_REINDEX_SQL = File.read(File.join(__dir__, 'postgresql', 'reindex-bpchar.sql')).freeze
  BPCHAR_REINDEX_MARKER = '/var/lib/pgsql/data/.foreman-bpchar-reindex'.freeze

  def postgresql_bpchar_maintenance
    version, cluster = local_postgresql_sql('postgres', <<~SQL).delete_suffix("\0").split('|')
      SELECT current_setting('server_version_num'), system_identifier FROM pg_catalog.pg_control_system();
    SQL
    return unless (150_020...160_000).cover?(version.to_i) || (160_016...170_000).cover?(version.to_i)
    return if File.exist?(BPCHAR_REINDEX_MARKER) && File.read(BPCHAR_REINDEX_MARKER).strip == cluster

    databases = local_postgresql_sql('postgres', 'SELECT datname FROM pg_catalog.pg_database WHERE datallowconn ORDER BY datname;').split("\0")
    databases.select! { |database| !local_postgresql_sql(database, BPCHAR_REINDEX_SQL).empty? }

    unless databases.empty?
      logger.notice("Rebuilding PostgreSQL bpchar indexes in #{databases.inspect}")
      stop_services
      start_services(['postgresql'])
      databases.each { |database| local_postgresql_sql(database, "#{BPCHAR_REINDEX_SQL}\n\\gexec\n") }
    end

    # Never mark a partial repair complete. A retry is independent of pg_upgrade.
    # Share the filename and cluster-identifier format with foremanctl.
    File.write(BPCHAR_REINDEX_MARKER, "#{cluster}\n")
  end
end

Kafo::HookContext.send(:include, PostgresqlIndexMaintenanceHookContextExtension)
