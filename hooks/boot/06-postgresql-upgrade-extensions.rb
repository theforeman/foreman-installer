require 'fileutils'

module PostgresqlUpgradeHookContextExtension
  POSTGRESQL_BPCHAR_REINDEX_PENDING = '/var/lib/foreman-installer/postgresql-bpchar-reindex-pending'.freeze

  def postgresql_bpchar_reindex_pending?
    File.exist?(POSTGRESQL_BPCHAR_REINDEX_PENDING)
  end

  def needs_postgresql_upgrade?(new_version)
    current_version.to_i < new_version.to_i
  rescue Errno::ENOENT
    false
  end

  def current_version
    File.read('/var/lib/pgsql/data/PG_VERSION').chomp
  end

  def os_needs_postgresql_upgrade?
    el9? && needs_postgresql_upgrade?(16)
  end

  def postgresql_upgrade(new_version)
    current = current_version.to_i
    upgrade_versions = postgresql_upgrade_path(current, new_version)
    if upgrade_versions.empty?
      return unless current == 16 && new_version.to_i == 16 && postgresql_bpchar_reindex_pending?

      logger.notice('Retrying post-upgrade PostgreSQL maintenance')
      stop_services
      finish_postgresql_upgrade(current)
      return
    end

    logger.notice("Performing upgrade of PostgreSQL from #{current} to #{new_version}")
    upgrade_versions.each do |version|
      migrate_postgresql_cluster(current, version)
      if version == 16
        # PG_VERSION now says 16. Record the work before starting the new server.
        FileUtils.mkdir_p(File.dirname(POSTGRESQL_BPCHAR_REINDEX_PENDING))
        FileUtils.touch(POSTGRESQL_BPCHAR_REINDEX_PENDING)
      end
      finish_postgresql_upgrade(version)
      current = version
    end
  end

  def postgresql_upgrade_path(current_version, new_version)
    current = current_version.to_i
    target = new_version.to_i
    return [] if current >= target

    path = postgresql_upgrade_paths[current]
    upgrade_versions = path&.take_while { |version| version <= target }
    return upgrade_versions if upgrade_versions&.last == target

    fail_and_exit("Cannot upgrade PostgreSQL #{current} to #{target} using supported upgrade steps")
  end

  def postgresql_upgrade_paths
    # EL9 requires PostgreSQL 15 as an intermediate step before 16.
    if el9?
      {
        13 => [15, 16],
        15 => [16],
      }
    else
      {}
    end
  end

  def migrate_postgresql_cluster(current_version, new_version)
    logger.notice("Upgrading PostgreSQL from #{current_version} to #{new_version}")

    stop_services

    logger.notice("Upgrading PostgreSQL packages")

    execute!("dnf module switch-to postgresql:#{new_version} -y", false, true)

    server_packages = ['postgresql', 'postgresql-server', 'postgresql-upgrade']
    ['postgresql-contrib', 'postgresql-docs'].each do |extra_package|
      if execute("rpm -q #{extra_package}", false, false)
        server_packages << extra_package
      end
    end

    ensure_packages(server_packages, 'latest')

    logger.notice("Migrating PostgreSQL data")

    # We need to know the collation and ctype of the DB as postgresql-setup --upgrade
    # doesn't detect those on its own: https://issues.redhat.com/browse/RHEL-58410
    # Package selection has replaced the target binaries and the cluster is down.
    # We have to start the cluster in single-user mode with the old postgres binary
    postgres_result = `echo "select datcollate,datctype from pg_database where datname='postgres';" | runuser -l postgres -c '/usr/lib64/pgsql/postgresql-#{current_version}/bin/postgres --single -D /var/lib/pgsql/data postgres'`
    data = {}
    postgres_result.each_line do |line|
      line.match(/dat(collate|ctype)\s+=\s+(\S+)/) do |m|
        data[m[1]] = m[2].delete('"')
      end
    end
    collate = data['collate']
    ctype = data['ctype']

    # puppetlabs-postgresql always sets data_directory in the config
    # see https://github.com/puppetlabs/puppetlabs-postgresql/issues/1576
    # however, one can't use postgresql-setup --upgrade if that value is set
    # see https://bugzilla.redhat.com/show_bug.cgi?id=1935301
    execute!("sed -i '/^data_directory/d' /var/lib/pgsql/data/postgresql.conf", false, true)

    preserve_previous_postgresql_data

    execute_as!('postgres', "PGSETUP_INITDB_OPTIONS=\"--lc-collate=#{collate} --lc-ctype=#{ctype} --locale=#{collate}\" postgresql-setup --upgrade", false, true)
  end

  def finish_postgresql_upgrade(new_version)
    logger.notice("Analyzing the new PostgreSQL cluster")

    start_services(['postgresql'])

    execute_as!('postgres', 'vacuumdb --all --analyze-in-stages', false, true)

    if new_version == 16
      reindex_postgresql_bpchar_indexes
      File.delete(POSTGRESQL_BPCHAR_REINDEX_PENDING)
    end

    logger.notice("Upgrade to PostgreSQL #{new_version} completed")
  end

  def reindex_postgresql_bpchar_indexes
    # PostgreSQL 16.16 disabled B-tree deduplication for bpchar. pg_upgrade
    # retains the old index metadata, so rebuild after reaching PostgreSQL 16,
    # while application services are still stopped.
    databases = postgresql_reindex_sql('postgres', <<~SQL, '--no-align', '--tuples-only', '--record-separator-zero')
      SELECT datname FROM pg_catalog.pg_database
      WHERE datallowconn
        AND pg_catalog.current_setting('server_version_num')::integer BETWEEN 160016 AND 169999
      ORDER BY datname;
    SQL
    return if databases.empty?

    logger.notice('Rebuilding PostgreSQL B-tree indexes that use bpchar_ops or bpchar_pattern_ops after upgrade')
    databases.b.split("\0").each do |database|
      postgresql_reindex_sql(database, <<~'SQL')
        SELECT pg_catalog.format('REINDEX INDEX %I.%I', n.nspname, c.relname)
        FROM pg_catalog.pg_index AS i
        JOIN pg_catalog.pg_class AS c ON c.oid = i.indexrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_catalog.pg_am AS am ON am.oid = c.relam
        WHERE i.indisvalid AND c.relkind = 'i' AND am.amname = 'btree'
          AND EXISTS (
            SELECT 1 FROM pg_catalog.pg_opclass AS opc
            WHERE opc.oid = ANY(i.indclass)
              AND opc.opcnamespace = 'pg_catalog'::pg_catalog.regnamespace
              AND opc.opcname IN ('bpchar_ops', 'bpchar_pattern_ops')
          )
        ORDER BY n.nspname, c.relname
        \gexec
      SQL
    end
  end

  def postgresql_reindex_sql(database, sql, *options)
    # Use a local socket with a literal database name, without a login shell or inherited libpq settings.
    env = { 'PATH' => '/usr/sbin:/usr/bin', 'PGDATABASE' => database }
    command = ['setpriv', '--reuid=postgres', '--regid=postgres', '--init-groups', '--',
               'psql', '-X', '--no-password', '--quiet', '--set=ON_ERROR_STOP=1', *options]
    stdout, success = execute_command(command, false, true, env, clean_env: true, stdin_data: sql, stdout_only: true)
    return stdout if success

    fail_and_exit("PostgreSQL post-upgrade index maintenance failed for #{database.inspect}. " \
                  'Check the installer log, correct the error, and rerun the installer before restarting Foreman services.')
  end

  def preserve_previous_postgresql_data
    previous_data_directory = '/var/lib/pgsql/data-old'
    return unless File.directory?(previous_data_directory)

    previous_version = File.read("#{previous_data_directory}/PG_VERSION").chomp
    preserved_data_directory = "#{previous_data_directory}-#{previous_version}"
    if File.exist?(preserved_data_directory)
      fail_and_exit("Cannot preserve PostgreSQL data: #{preserved_data_directory} already exists")
    end

    execute!("mv #{previous_data_directory} #{preserved_data_directory}", false, true)
  end

  def check_postgresql_storage(new_version = 16)
    # Each pg_upgrade step keeps the previous cluster in data-old and creates a new data directory.
    current_postgres_dir = '/var/lib/pgsql/data'
    new_postgres_dir = '/var/lib/pgsql'

    begin
      current = current_version.to_i
      upgrade_count = postgresql_upgrade_path(current, new_version).length
      postgres_size = `du --bytes --summarize #{current_postgres_dir}`.split[0].to_i
      required_space = postgres_size * upgrade_count

      if available_space(new_postgres_dir) < required_space
        required_megabytes = (required_space / 1024) / 1024
        fail_and_exit "The PostgreSQL upgrade requires at least #{required_megabytes} MB of storage to be available at #{new_postgres_dir}."
      end
    rescue StandardError
      fail_and_exit 'Failed to verify available disk space'
    end
  end
end

Kafo::HookContext.send(:include, PostgresqlUpgradeHookContextExtension)
