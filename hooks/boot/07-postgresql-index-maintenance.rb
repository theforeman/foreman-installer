module PostgresqlIndexMaintenanceHookContextExtension
  BPCHAR_REINDEX_SQL = File.read(File.join(__dir__, 'postgresql', 'reindex-bpchar.sql')).freeze
  BPCHAR_REINDEX_MARKER = '.foreman-bpchar-reindex'.freeze

  def postgresql_cluster_command(*command)
    stdout, stderr, status = Open3.capture3(*command)
    stderr.each_line { |line| log_and_say(:debug, line.chomp, false, true) }
    fail_and_exit('Failed to read local PostgreSQL cluster configuration. Check the installer log for details.') unless status.success?
    stdout.chomp
  end

  def debian_postgresql_main_cluster
    return unless File.executable?('/usr/bin/pg_lsclusters')

    clusters = postgresql_cluster_command('/usr/bin/pg_lsclusters', '--no-header', '--start-conf').lines.map(&:split)
    clusters.select! { |entry| entry[1] == 'main' }
    if clusters.length > 1
      # Exclude retained clusters before probing their possibly missing binaries.
      clusters.reject! do |entry|
        flags = entry[3].split(',')
        flags.include?('down') && flags.include?('manual')
      end
      fail_and_exit('Multiple PostgreSQL main clusters found; cannot identify the installer-managed cluster') unless clusters.length == 1
    end
    clusters.first
  end

  def postgresql_maintenance_cluster
    # Identify the existing main cluster independently of this run's requested
    # application endpoint, which Puppet may change after maintenance.
    case facts[:os][:family]
    when 'Debian'
      cluster = debian_postgresql_main_cluster
      return unless cluster

      version = cluster.first
      binary = "/usr/lib/postgresql/#{version}/bin/postgres"
      config = "/etc/postgresql/#{version}/main"
      service = "postgresql@#{version}-main"
    when 'RedHat'
      return unless File.file?('/var/lib/pgsql/data/PG_VERSION')

      binary = 'postgres'
      config = '/var/lib/pgsql/data'
      service = 'postgresql'
    else
      return
    end

    command = ['runuser', '-u', 'postgres', '--', 'env', '-i', 'PATH=/usr/bin:/usr/sbin', binary, '-D', config, '-C']
    data = postgresql_cluster_command(*command, 'data_directory')
    return unless File.file?(File.join(data, 'PG_VERSION'))

    port = postgresql_cluster_command(*command, 'port').to_i
    # postgres supplies its compiled default for an absent setting; an empty
    # value explicitly disables sockets and must not select another server.
    socket = postgresql_cluster_command(*command, 'unix_socket_directories').split(',').map(&:strip).reject(&:empty?).first
    fail_and_exit('No local PostgreSQL socket configured for the installer-managed cluster') unless socket
    { port: port, host: socket, service: service }
  end

  def postgresql_bpchar_maintenance(cluster)
    connection = cluster.slice(:port, :host)
    version, identifier = local_postgresql_sql('postgres', <<~SQL, **connection).delete_suffix("\0").split('|')
      SELECT current_setting('server_version_num'), system_identifier FROM pg_catalog.pg_control_system();
    SQL
    fixed_versions = [140_025...150_000, 150_020...160_000, 160_016...170_000, 170_012...180_000, 180_007...190_000]
    return unless fixed_versions.any? { |versions| versions.cover?(version.to_i) }

    # Query the connected server: OS upgrades can leave an older cluster in use,
    # and data_directory can differ from the distribution's default path.
    data_directory = local_postgresql_sql('postgres', 'SHOW data_directory;', **connection).delete_suffix("\0")
    marker = File.join(data_directory, BPCHAR_REINDEX_MARKER)
    return if File.exist?(marker) && File.read(marker).strip == identifier

    databases = local_postgresql_sql('postgres', 'SELECT datname FROM pg_catalog.pg_database WHERE datallowconn ORDER BY datname;', **connection).split("\0")
    databases.select! { |database| !local_postgresql_sql(database, BPCHAR_REINDEX_SQL, **connection).empty? }

    unless databases.empty?
      logger.notice("Rebuilding PostgreSQL bpchar indexes in #{databases.inspect}")
      # Keep the connected cluster running, including Debian clusters that are
      # started manually rather than by the postgresql umbrella service.
      stop_application_services
      databases.each { |database| local_postgresql_sql(database, "#{BPCHAR_REINDEX_SQL}\n\\gexec\n", **connection) }
    end

    # Never mark a partial repair complete. A retry is independent of pg_upgrade.
    # Share the filename and cluster-identifier format with foremanctl.
    File.write(marker, "#{identifier}\n")
  end
end

Kafo::HookContext.send(:include, PostgresqlIndexMaintenanceHookContextExtension)
