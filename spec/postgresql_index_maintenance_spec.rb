require 'spec_helper'
require 'kafo/hook_context'
require 'tmpdir'
require 'fileutils'
require_relative '../hooks/boot/01-kafo-hook-extensions'
require_relative '../hooks/boot/04-services'
require_relative '../hooks/boot/07-postgresql-index-maintenance'

describe PostgresqlIndexMaintenanceHookContextExtension do
  let(:logger) { instance_double(Kafo::Logger, notice: nil) }
  let(:context_class) { Kafo::HookContext }
  let(:context) { context_class.new(nil, logger) }
  let(:cluster) { { port: 5433, host: '/run/managed-postgresql', service: 'postgresql@17-main' } }
  let(:connection) { cluster.slice(:port, :host) }
  let(:query) { described_class::BPCHAR_REINDEX_SQL }

  around do |example|
    Dir.mktmpdir do |directory|
      @data_directory = directory
      example.run
    end
  end

  before do
    allow(context).to receive_messages(stop_services: nil, start_services: nil)
    allow(context).to receive(:local_postgresql_sql).with('postgres', /server_version_num/, **connection).and_return("160016|123\0")
    allow(context).to receive(:local_postgresql_sql).with('postgres', 'SHOW data_directory;', **connection).and_return("#{@data_directory}\0")
    allow(context).to receive(:local_postgresql_sql).with('postgres', /SELECT datname/, **connection).and_return("foreman\0custom db\0")
    allow(context).to receive(:local_postgresql_sql).with('foreman', query, **connection).and_return("REINDEX INDEX public.example\0")
    allow(context).to receive(:local_postgresql_sql).with('custom db', query, **connection).and_return('')
  end

  def marker
    File.join(@data_directory, described_class::BPCHAR_REINDEX_MARKER)
  end

  it 'repairs only databases with candidates and records completion after the rebuild' do
    services = ServicesHookContextExtension::ALL_POSSIBLE_SERVICES - ['postgresql*']
    expect(context).to receive(:stop_services).with(services).ordered
    expect(context).to receive(:local_postgresql_sql).with('foreman', "#{query}\n\\gexec\n", **connection).ordered do
      expect(File).not_to exist(marker)
    end

    context.postgresql_bpchar_maintenance(cluster)

    expect(File.read(marker)).to eq("123\n")
    expect(context).not_to have_received(:start_services)
    context.postgresql_bpchar_maintenance(cluster) # The same cluster is skipped after success.
  end

  it 'does not stop services if no candidate indexes exist' do
    allow(context).to receive(:local_postgresql_sql).with('foreman', query, **connection).and_return('')

    context.postgresql_bpchar_maintenance(cluster)

    expect(context).not_to have_received(:stop_services)
    expect(File.read(marker)).to eq("123\n")
  end

  %w[services reindex].each do |failure|
    it "retries after #{failure} fails without depending on the major-upgrade state" do
      if failure == 'services'
        allow(context).to receive(:stop_services).and_raise('injected failure')
      else
        allow(context).to receive(:local_postgresql_sql).with('foreman', "#{query}\n\\gexec\n", **connection).and_raise('injected failure')
      end

      expect { context.postgresql_bpchar_maintenance(cluster) }.to raise_error('injected failure')
      expect(File).not_to exist(marker)

      allow(context).to receive(:stop_services).and_return(nil)
      allow(context).to receive(:local_postgresql_sql).with('foreman', "#{query}\n\\gexec\n", **connection).and_return('')
      context.postgresql_bpchar_maintenance(cluster)
      expect(File.read(marker)).to eq("123\n")
    end
  end

  ['', "\n", " \n\t"].each do |suffix|
    it "recognizes completion with trailing whitespace #{suffix.inspect}" do
      content = "123#{suffix}"
      File.write(marker, content)

      context.postgresql_bpchar_maintenance(cluster)

      expect(context).not_to have_received(:stop_services)
      expect(context).not_to have_received(:local_postgresql_sql).with('postgres', /SELECT datname/, **connection)
      expect(File.read(marker)).to eq(content)
    end
  end

  it 'does not reuse completion from a different cluster' do
    File.write(marker, 'old-cluster')
    allow(context).to receive(:local_postgresql_sql).with('foreman', "#{query}\n\\gexec\n", **connection).and_return('')

    context.postgresql_bpchar_maintenance(cluster)

    expect(File.read(marker)).to eq("123\n")
  end

  [130_023, 140_015, 140_024, 150_019, 160_015, 170_011, 180_000, 180_006, 190_000].each do |version|
    it "does not repair PostgreSQL #{version} before or outside the supported fixed releases" do
      allow(context).to receive(:local_postgresql_sql).with('postgres', /server_version_num/, **connection).and_return("#{version}|123\0")

      context.postgresql_bpchar_maintenance(cluster)

      expect(context).not_to have_received(:stop_services)
      expect(context).not_to have_received(:local_postgresql_sql).with('postgres', 'SHOW data_directory;', **connection)
      expect(File).not_to exist(marker)
    end
  end

  [140_025, 150_020, 160_016, 170_012, 180_007, 180_008].each do |version|
    it "supports the fixed PostgreSQL release #{version}" do
      allow(context).to receive(:local_postgresql_sql).with('postgres', /server_version_num/, **connection).and_return("#{version}|123\0")
      allow(context).to receive(:local_postgresql_sql).with('foreman', "#{query}\n\\gexec\n", **connection).and_return('')

      context.postgresql_bpchar_maintenance(cluster)

      expect(File.read(marker)).to eq("123\n")
    end
  end

  ['14/main', '17/main', 'custom data'].each do |path|
    it "stores completion in the connected cluster's data directory #{path}" do
      @data_directory = File.join(@data_directory, path)
      FileUtils.mkdir_p(@data_directory)
      allow(context).to receive(:local_postgresql_sql).with('postgres', 'SHOW data_directory;', **connection).and_return("#{@data_directory}\0")
      # Debian 13 may still run PostgreSQL 14 after an OS upgrade.
      version = (path == '14/main') ? 140_025 : 170_012
      allow(context).to receive(:local_postgresql_sql).with('postgres', /server_version_num/, **connection).and_return("#{version}|123\0")
      allow(context).to receive(:local_postgresql_sql).with('foreman', "#{query}\n\\gexec\n", **connection).and_return('')
      expect(context).not_to receive(:facts)

      context.postgresql_bpchar_maintenance(cluster)

      expect(File.read(marker)).to eq("123\n")
      context.postgresql_bpchar_maintenance(cluster)
    end
  end

  context 'when Kafo evaluates boot hooks in separate instances' do
    let(:context_class) do
      klass = Class.new(Kafo::HookContext)
      stub_const('Kafo::HookContext', klass)
      # require_relative normally exposes this name globally in the specs.
      # Kafo's instance_eval loader does not put it in the global namespace.
      hide_const('ServicesHookContextExtension')
      %w[04-services 07-postgresql-index-maintenance].each do |name|
        path = File.expand_path("../hooks/boot/#{name}.rb", __dir__)
        klass.new(nil, logger).instance_eval(File.read(path), path)
      end
      klass
    end

    it 'can stop applications and complete the repair through the loaded extensions' do
      allow(context).to receive(:local_postgresql_sql).with('foreman', "#{query}\n\\gexec\n", **connection).and_return('')

      context.postgresql_bpchar_maintenance(cluster)

      expect(context).to have_received(:stop_services)
      expect(File.read(marker)).to eq("123\n")
    end
  end
end
