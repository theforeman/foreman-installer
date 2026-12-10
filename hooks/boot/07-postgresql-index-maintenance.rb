require 'open3'

module PostgresqlIndexMaintenanceHookContextExtension
  BPCHAR_REINDEX_SQL = File.read(File.join(__dir__, 'postgresql', 'reindex-bpchar.sql')).freeze
  BPCHAR_REINDEX_MARKER = '/var/lib/pgsql/data/.foreman-bpchar-reindex'.freeze

  # This process boundary is local to index maintenance. Existing command
  # execution helpers keep their combined-output and login-shell behavior.
  def postgresql_index_sql(database, sql)
    command = ['runuser', '-u', 'postgres', '--', 'env', '-i',
               'PATH=/usr/bin:/usr/sbin', "PGDATABASE=#{database}",
               'psql', '-X', '-q', '-A', '-t', '-0', '--no-password', '--set=ON_ERROR_STOP=1']
    stdout, stderr, status = Open3.capture3(*command, stdin_data: sql)
    stderr.each_line { |line| log_and_say(:debug, line.chomp, false, true) }
    unless status.success?
      fail_and_exit("PostgreSQL index maintenance failed in #{database.inspect}. " \
                    'Correct the error in the installer log and rerun the installer before restarting application services.')
    end
    stdout
  end

  def postgresql_bpchar_maintenance
    version, cluster = postgresql_index_sql('postgres', <<~SQL).delete_suffix("\0").split('|')
      SELECT current_setting('server_version_num'), system_identifier FROM pg_catalog.pg_control_system();
    SQL
    return unless (150_020...160_000).cover?(version.to_i) || (160_016...170_000).cover?(version.to_i)
    return if File.exist?(BPCHAR_REINDEX_MARKER) && File.read(BPCHAR_REINDEX_MARKER).strip == cluster

    databases = postgresql_index_sql('postgres', 'SELECT datname FROM pg_catalog.pg_database WHERE datallowconn ORDER BY datname;').split("\0")
    databases.select! { |database| !postgresql_index_sql(database, BPCHAR_REINDEX_SQL).empty? }

    unless databases.empty?
      logger.notice("Rebuilding PostgreSQL bpchar indexes in #{databases.inspect}")
      stop_services
      start_services(['postgresql'])
      databases.each { |database| postgresql_index_sql(database, "#{BPCHAR_REINDEX_SQL}\n\\gexec\n") }
    end

    # Never mark a partial repair complete. A retry is independent of pg_upgrade.
    # Share the filename and cluster-identifier format with foremanctl.
    File.write(BPCHAR_REINDEX_MARKER, "#{cluster}\n")
  end
end

Kafo::HookContext.send(:include, PostgresqlIndexMaintenanceHookContextExtension)
