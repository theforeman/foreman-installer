require 'spec_helper'
require 'kafo/hook_context'
require_relative '../hooks/boot/01-kafo-hook-extensions'
require_relative '../hooks/boot/07-postgresql-index-maintenance'

describe 'PostgreSQL maintenance cluster discovery' do
  let(:context) { Kafo::HookContext.new(nil, instance_double(Kafo::Logger)) }
  let(:inventory) do
    "14 main 5432 down,manual,binaries_missing postgres /retained /log\n17 other 5432 online,auto postgres /other /log\n17 main 5433 down,auto postgres /custom /log\n"
  end
  let(:command) { %w[runuser -u postgres -- env -i PATH=/usr/bin:/usr/sbin /usr/lib/postgresql/17/bin/postgres -D /etc/postgresql/17/main -C] }
  let(:service) { 'postgresql@17-main' }

  before do
    allow(File).to receive(:file?).and_call_original
    allow(File).to receive(:executable?).with('/usr/bin/pg_lsclusters').and_return(true)
    allow(File).to receive(:file?).with('/custom data/PG_VERSION').and_return(true)
    allow(context).to receive(:facts).and_return(os: { family: 'Debian' })
    allow(context).to receive(:postgresql_cluster_command).with('/usr/bin/pg_lsclusters', '--no-header', '--start-conf').and_return(inventory)
    allow(context).to receive(:postgresql_cluster_command).with(*command, 'data_directory').and_return('/custom data')
    allow(context).to receive(:postgresql_cluster_command).with(*command, 'port').and_return('5433')
    allow(context).to receive(:postgresql_cluster_command).with(*command, 'unix_socket_directories').and_return('/run/custom socket, /tmp')
  end

  # Entries specify version, cluster name and status; selection ignores ports.
  [
    ['no clusters', [], nil],
    ['only an unrelated cluster', [['17', 'other', 'online,auto']], nil],
    ['one online main', [['17', 'main', 'online,auto']], '17'],
    ['one stopped main', [['17', 'main', 'down,auto']], '17'],
    ['one stopped manual main', [['17', 'main', 'down,manual']], '17'],
    ['retained old main', [['14', 'main', 'down,manual'], ['17', 'main', 'online,auto']], '17'],
    ['stopped current main', [['14', 'main', 'down,manual'], ['17', 'main', 'down,auto']], '17'],
    ['missing retained binary', [['14', 'main', 'down,manual,binaries_missing'], ['17', 'main', 'online,auto']], '17'],
    ['reordered retained flags', [['14', 'main', 'binaries_missing,manual,down'], ['17', 'main', 'online,auto']], '17'],
    ['two auto mains', [['14', 'main', 'down,auto'], ['17', 'main', 'online,auto']], :ambiguous],
    ['old manual main online', [['14', 'main', 'online,manual'], ['17', 'main', 'online,auto']], :ambiguous],
    ['all mains parked', [['14', 'main', 'down,manual'], ['17', 'main', 'down,manual']], :ambiguous],
  ].each do |description, entries, selected|
    it "selects safely with #{description}" do
      rows = entries.map { |version, name, status| "#{version} #{name} 5432 #{status} postgres /data /log\n" }.join
      allow(context).to receive(:postgresql_cluster_command).with('/usr/bin/pg_lsclusters', '--no-header', '--start-conf').and_return(rows)
      if selected == :ambiguous
        expect(context).to receive(:fail_and_exit).with(/Multiple PostgreSQL main clusters/).and_raise(SystemExit)
        expect { context.debian_postgresql_main_cluster }.to raise_error(SystemExit)
      else
        expect(context.debian_postgresql_main_cluster&.first).to eq(selected)
      end
    end
  end

  shared_examples 'an installer-managed cluster' do
    it 'returns the existing endpoint independently of requested application settings' do
      expect(context).not_to receive(:load_db_config)
      expect(context.postgresql_maintenance_cluster).to eq(port: 5433, host: '/run/custom socket', service: service)
    end

    it 'returns nil without starting the server if the data directory is not initialized' do
      allow(File).to receive(:file?).with('/custom data/PG_VERSION').and_return(false)
      expect(context.postgresql_maintenance_cluster).to be_nil
    end

    it 'uses the socket default reported by postgres when the setting is omitted' do
      allow(context).to receive(:postgresql_cluster_command).with(*command, 'unix_socket_directories').and_return('/var/run/postgresql')
      expect(context.postgresql_maintenance_cluster[:host]).to eq('/var/run/postgresql')
    end

    it 'fails when sockets are explicitly disabled' do
      allow(context).to receive(:postgresql_cluster_command).with(*command, 'unix_socket_directories').and_return('')
      expect(context).to receive(:fail_and_exit).with(/No local PostgreSQL socket/).and_raise(SystemExit)
      expect { context.postgresql_maintenance_cluster }.to raise_error(SystemExit)
    end
  end

  include_examples 'an installer-managed cluster'

  it 'returns nil when PostgreSQL is not installed yet' do
    allow(File).to receive(:executable?).with('/usr/bin/pg_lsclusters').and_return(false)
    expect(context.postgresql_maintenance_cluster).to be_nil
    expect(context).not_to have_received(:postgresql_cluster_command)
  end

  it 'returns nil when no managed cluster exists' do
    allow(context).to receive(:postgresql_cluster_command).with('/usr/bin/pg_lsclusters', '--no-header', '--start-conf').and_return('')
    expect(context.postgresql_maintenance_cluster).to be_nil
  end

  it 'never probes the retained cluster binary while reading the selected endpoint' do
    old_command = command.map { |argument| argument.gsub('/17/', '/14/') }
    expect(context).not_to receive(:postgresql_cluster_command).with(*old_command, anything)
    expect(context.postgresql_maintenance_cluster[:service]).to eq(service)
  end

  context 'on EL' do
    let(:command) { %w[runuser -u postgres -- env -i PATH=/usr/bin:/usr/sbin postgres -D /var/lib/pgsql/data -C] }
    let(:service) { 'postgresql' }

    before do
      allow(context).to receive(:facts).and_return(os: { family: 'RedHat' })
      allow(File).to receive(:file?).with('/var/lib/pgsql/data/PG_VERSION').and_return(true)
    end

    include_examples 'an installer-managed cluster'

    it 'does not inspect configuration before PostgreSQL is initialized' do
      allow(File).to receive(:file?).with('/var/lib/pgsql/data/PG_VERSION').and_return(false)
      expect(context.postgresql_maintenance_cluster).to be_nil
      expect(context).not_to have_received(:postgresql_cluster_command)
    end
  end

  [
    ['inventory discovery', ['/usr/bin/pg_lsclusters', '--no-header', '--start-conf']],
    ['selected current binary', nil],
  ].each do |description, failed_command|
    it "keeps failures in #{description} fatal" do
      allow(context).to receive(:postgresql_cluster_command).and_call_original
      allow(context).to receive(:log_and_say)
      allow(context).to receive(:postgresql_cluster_command).with('/usr/bin/pg_lsclusters', '--no-header', '--start-conf').and_return(inventory) unless failed_command
      status = instance_double(Process::Status, success?: false)
      expect(Open3).to receive(:capture3).with(*(failed_command || [*command, 'data_directory'])).and_return(['', 'inspection failed', status])
      expect(context).to receive(:fail_and_exit).with(/Failed to read local PostgreSQL cluster configuration/).and_raise(SystemExit)
      expect { context.postgresql_maintenance_cluster }.to raise_error(SystemExit)
    end
  end
end
