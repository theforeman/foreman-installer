require 'spec_helper'
require 'kafo/hook_context'
require 'tmpdir'

require_relative '../hooks/boot/01-kafo-hook-extensions'
require_relative '../hooks/boot/06-postgresql-upgrade-extensions'

describe PostgresqlUpgradeHookContextExtension do
  let(:kafo) { instance_double(Kafo::KafoConfigure) }
  let(:logger) { instance_double(Kafo::Logger) }
  let(:context) { Kafo::HookContext.new(kafo, logger) }

  describe '.needs_postgresql_upgrade?' do
    subject { context.needs_postgresql_upgrade?(16) }

    it 'returns true for PostgreSQL 13' do
      expect(File).to receive(:read).with('/var/lib/pgsql/data/PG_VERSION').and_return('13')
      expect(subject).to be_truthy
    end

    it 'returns false for PostgreSQL 16' do
      expect(File).to receive(:read).with('/var/lib/pgsql/data/PG_VERSION').and_return('16')
      expect(subject).to be_falsy
    end

    it 'returns false when no PostgreSQL version file was found' do
      expect(File).to receive(:read).with('/var/lib/pgsql/data/PG_VERSION').and_raise(Errno::ENOENT)
      expect(subject).to be_falsy
    end
  end

  describe '.os_needs_postgresql_upgrade?' do
    before do
      allow(context).to receive(:el9?).and_return(false)
      allow(context).to receive(:needs_postgresql_upgrade?).with(16).and_return(true)
    end

    it 'runs on EL9' do
      allow(context).to receive(:el9?).and_return(true)
      expect(context.os_needs_postgresql_upgrade?).to be_truthy
    end

    it 'does not run on EL10' do
      allow(context).to receive(:el10?).and_return(true)
      expect(context.os_needs_postgresql_upgrade?).to be_falsy
    end

    it 'does not run on other operating systems' do
      expect(context.os_needs_postgresql_upgrade?).to be_falsy
    end
  end

  describe '.postgresql_upgrade_path' do
    subject { context.postgresql_upgrade_path(source, 16) }

    before do
      allow(context).to receive(:el9?).and_return(false)
    end

    context 'on EL9' do
      let(:source) { 13 }

      it 'upgrades PostgreSQL 13 through 15 to 16' do
        allow(context).to receive(:el9?).and_return(true)
        expect(subject).to eq([15, 16])
      end
    end
  end

  describe '.postgresql_upgrade' do
    let(:logger) { instance_double(Kafo::Logger, notice: nil) }
    let(:pre_hook) { File.read(File.expand_path('../hooks/pre/30-upgrade_postgresql.rb', __dir__)) }

    around do |example|
      Dir.mktmpdir do |directory|
        @pending = File.join(directory, 'state', 'reindex-pending')
        example.run
      end
    end

    before do
      stub_const('PostgresqlUpgradeHookContextExtension::POSTGRESQL_BPCHAR_REINDEX_PENDING', @pending)
      allow(context).to receive(:logger).and_return(logger)
      allow(context).to receive(:current_version).and_return('13')
      allow(context).to receive(:el9?).and_return(false)
      allow(context).to receive_messages(migrate_postgresql_cluster: nil, start_services: nil, execute_as!: nil)
      allow(context).to receive(:reindex_postgresql_bpchar_indexes)
    end

    it 'runs the supported two-step EL9 upgrade and rebuilds affected indexes after the final hop' do
      allow(context).to receive(:el9?).and_return(true)

      expect(context).to receive(:migrate_postgresql_cluster).with(13, 15).ordered
      expect(context).to receive(:execute_as!).with('postgres', 'vacuumdb --all --analyze-in-stages', false, true).ordered
      expect(context).to receive(:migrate_postgresql_cluster).with(15, 16).ordered
      expect(context).to receive(:reindex_postgresql_bpchar_indexes).ordered

      context.postgresql_upgrade(16)

      expect(logger).to have_received(:notice).with('Performing upgrade of PostgreSQL from 13 to 16')
      expect(File).not_to exist(@pending)
    end

    it 'does not run the PostgreSQL 16 repair for an upgrade ending on PostgreSQL 15' do
      allow(context).to receive(:el9?).and_return(true)

      expect(context).to receive(:migrate_postgresql_cluster).with(13, 15)
      expect(context).not_to receive(:reindex_postgresql_bpchar_indexes)
      context.postgresql_upgrade(15)
      expect(File).not_to exist(@pending)
    end

    context 'when migrating the final hop to PostgreSQL 16' do
      let(:migration) { /postgresql-setup --upgrade\z/ }
      let(:analyze) { 'vacuumdb --all --analyze-in-stages' }

      before do
        allow(context).to receive(:migrate_postgresql_cluster).and_call_original
        allow(context).to receive_messages(el9?: true, local_postgresql?: true, current_version: '15',
                                           stop_services: nil, start_services: nil, execute!: nil, execute: false,
                                           ensure_packages: nil, preserve_previous_postgresql_data: nil)
        allow(context).to receive(:`).with(/postgres --single/).and_return('')
        allow(context).to receive(:app_value).with(:noop).and_return(false)
        allow(context).to receive(:execute_as!).with('postgres', analyze, false, true)
      end

      it 'does not schedule maintenance if migration itself fails' do
        expect(context).to receive(:execute_as!).with('postgres', migration, false, true).and_raise(SystemExit.new(1))
        expect { context.instance_eval(pre_hook) }.to raise_error(SystemExit)
        expect(File).not_to exist(@pending)
        expect(context).not_to have_received(:start_services)
      end

      %i[startup analyze reindex].each do |failure|
        it "resumes maintenance without another migration after #{failure} fails" do
          expect(context).to receive(:execute_as!).with('postgres', migration, false, true).once do
            allow(context).to receive(:current_version).and_return('16')
          end
          case failure
          when :startup
            expect(context).to receive(:start_services).with(['postgresql']).and_raise(SystemExit.new(1))
          when :analyze
            expect(context).to receive(:execute_as!).with('postgres', analyze, false, true).and_raise(SystemExit.new(1))
          when :reindex
            expect(context).to receive(:reindex_postgresql_bpchar_indexes).and_raise(SystemExit.new(1))
          end

          expect { context.instance_eval(pre_hook) }.to raise_error(SystemExit)
          expect(File).to exist(@pending)

          expect(context).to receive(:stop_services).ordered
          expect(context).to receive(:start_services).with(['postgresql']).ordered
          expect(context).to receive(:execute_as!).with('postgres', analyze, false, true).ordered
          expect(context).to receive(:reindex_postgresql_bpchar_indexes).ordered
          context.instance_eval(pre_hook)
          expect(File).not_to exist(@pending)
          context.instance_eval(pre_hook) # No further work once maintenance has succeeded.
        end
      end
    end

    it 'leaves a pending retry untouched in noop mode' do
      FileUtils.mkdir_p(File.dirname(@pending))
      FileUtils.touch(@pending)
      allow(context).to receive_messages(el9?: true, local_postgresql?: true, current_version: '16')
      allow(context).to receive(:app_value).with(:noop).and_return(true)

      expect(context).not_to receive(:postgresql_upgrade)
      context.instance_eval(pre_hook)
      expect(File).to exist(@pending)
    end

    it 'does not retry against an external PostgreSQL database' do
      FileUtils.mkdir_p(File.dirname(@pending))
      FileUtils.touch(@pending)
      allow(context).to receive_messages(el9?: true, local_postgresql?: false, current_version: '16')

      expect(context).not_to receive(:postgresql_upgrade)
      context.instance_eval(pre_hook)
    end

    it 'does not run the retry on EL10' do
      FileUtils.mkdir_p(File.dirname(@pending))
      FileUtils.touch(@pending)
      allow(context).to receive_messages(local_postgresql?: true, current_version: '16')

      expect(context).not_to receive(:postgresql_upgrade)
      context.instance_eval(pre_hook)
    end

    it 'does not rebuild indexes when PostgreSQL is already on the target major version' do
      allow(context).to receive(:current_version).and_return('16')

      context.postgresql_upgrade(16)

      expect(context).not_to have_received(:reindex_postgresql_bpchar_indexes)
    end
  end

  describe '.migrate_postgresql_cluster' do
    let(:logger) { instance_double(Kafo::Logger, notice: nil) }
    let(:locale_query) do
      "echo \"select datcollate,datctype from pg_database where datname='postgres';\" | runuser -l postgres -c '/usr/lib64/pgsql/postgresql-13/bin/postgres --single -D /var/lib/pgsql/data postgres'"
    end
    let(:locale_result) do
      <<~PSQL
        1: datcollate = "en_US.UTF-8"
        2: datctype = "en_US.UTF-8"
      PSQL
    end

    before do
      allow(context).to receive(:logger).and_return(logger)
      allow(context).to receive_messages(
        execute!: nil,
        execute: false,
        execute_as!: nil,
        stop_services: nil,
        ensure_packages: nil,
        start_services: nil,
        preserve_previous_postgresql_data: nil
      )
      allow(context).to receive(:`).with(locale_query).and_return(locale_result)
    end

    it 'switches the EL9 DNF module and installs the upgrade packages' do
      context.migrate_postgresql_cluster(13, 15)

      expect(context).to have_received(:execute!).with('dnf module switch-to postgresql:15 -y', false, true)
      expect(context).to have_received(:ensure_packages).with(
        ['postgresql', 'postgresql-server', 'postgresql-upgrade'], 'latest'
      )
    end
  end

  describe '.reindex_postgresql_bpchar_indexes' do
    let(:logger) { instance_double(Kafo::Logger, notice: nil) }

    it 'does not issue REINDEX when there are no databases on an affected PostgreSQL 16 server' do
      expect(context).to receive(:postgresql_reindex_sql).with(
        'postgres', /server_version_num.*BETWEEN 160016 AND 169999/, '--no-align', '--tuples-only', '--record-separator-zero'
      ).once.and_return('')

      context.reindex_postgresql_bpchar_indexes
    end

    it 'rebuilds only bpchar_ops and bpchar_pattern_ops B-tree indexes in each connectable database' do
      expect(context).to receive(:postgresql_reindex_sql).with(
        'postgres', /datallowconn/, '--no-align', '--tuples-only', '--record-separator-zero'
      ).and_return("foreman\0custom db\0")

      sql = /REINDEX INDEX %I\.%I.*am\.amname = 'btree'.*opc\.opcname IN \('bpchar_ops', 'bpchar_pattern_ops'\).*\\gexec/m
      expect(context).to receive(:postgresql_reindex_sql).with('foreman', sql)
      expect(context).to receive(:postgresql_reindex_sql).with('custom db', sql)

      context.reindex_postgresql_bpchar_indexes
    end
  end

  describe '.postgresql_reindex_sql' do
    it 'passes a literal database name and SQL to a non-login psql process, logging to file only' do
      database = "test' db=1"
      sql = "SELECT 1;\n"
      command = %w[setpriv --reuid=postgres --regid=postgres --init-groups -- psql -X --no-password --quiet --set=ON_ERROR_STOP=1 --tuples-only]
      expect(context).to receive(:execute_command).with(
        command, false, true, { 'PATH' => '/usr/sbin:/usr/bin', 'PGDATABASE' => database },
        clean_env: true, stdin_data: sql, stdout_only: true
      ).and_return(["foreman\0", true])

      expect(context.postgresql_reindex_sql(database, sql, '--tuples-only')).to eq("foreman\0")
    end

    it 'stops the installer and tells the user to retry if index maintenance fails' do
      allow(context).to receive(:execute_command).and_return(['', false])
      allow(context).to receive(:fail_and_exit).and_raise(SystemExit.new(1))

      expect { context.postgresql_reindex_sql('foreman', 'SELECT 1;') }.to raise_error(SystemExit)
      expect(context).to have_received(:fail_and_exit).with(/maintenance failed for "foreman".*rerun the installer/)
    end
  end

  describe '.preserve_previous_postgresql_data' do
    it 'renames the previous data directory with its PostgreSQL version' do
      expect(File).to receive(:directory?).with('/var/lib/pgsql/data-old').and_return(true)
      expect(File).to receive(:read).with('/var/lib/pgsql/data-old/PG_VERSION').and_return('15')
      expect(File).to receive(:exist?).with('/var/lib/pgsql/data-old-15').and_return(false)
      expect(context).to receive(:execute!).with('mv /var/lib/pgsql/data-old /var/lib/pgsql/data-old-15', false, true)

      context.preserve_previous_postgresql_data
    end
  end

  describe '.check_postgresql_storage' do
    before do
      allow(context).to receive(:current_version).and_return('13')
      allow(context).to receive(:`).with('du --bytes --summarize /var/lib/pgsql/data').and_return("1024 /var/lib/pgsql/data\n")
      allow(context).to receive(:available_space).with('/var/lib/pgsql').and_return(2048)
      allow(context).to receive(:el9?).and_return(false)
    end

    it 'accounts for both EL9 upgrade steps' do
      allow(context).to receive(:el9?).and_return(true)

      expect(context.check_postgresql_storage(16)).to be_nil
    end
  end

  describe 'EL10 Hiera configuration' do
    it 'selects PostgreSQL 16 without enabling DNF module management' do
      config = load_config_yaml('foreman.hiera/family/RedHat-10.yaml')
      expect(config['postgresql::globals::manage_dnf_module']).to be(false)
      expect(config['postgresql::globals::version']).to eq('16')
    end
  end
end
