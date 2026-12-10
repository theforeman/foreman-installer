require 'spec_helper'
require 'kafo/hook_context'
require 'tmpdir'
require_relative '../hooks/boot/01-kafo-hook-extensions'
require_relative '../hooks/boot/07-postgresql-index-maintenance'

describe PostgresqlIndexMaintenanceHookContextExtension do
  let(:logger) { instance_double(Kafo::Logger, notice: nil) }
  let(:context) { Kafo::HookContext.new(nil, logger) }
  let(:query) { described_class::BPCHAR_REINDEX_SQL }

  around do |example|
    Dir.mktmpdir do |directory|
      @marker = File.join(directory, 'complete')
      example.run
    end
  end

  before do
    stub_const('PostgresqlIndexMaintenanceHookContextExtension::BPCHAR_REINDEX_MARKER', @marker)
    allow(context).to receive_messages(stop_services: nil, start_services: nil)
    allow(context).to receive(:postgresql_index_sql).with('postgres', /server_version_num/).and_return("160016|123\0")
    allow(context).to receive(:postgresql_index_sql).with('postgres', /SELECT datname/).and_return("foreman\0custom db\0")
    allow(context).to receive(:postgresql_index_sql).with('foreman', query).and_return("REINDEX INDEX public.example\0")
    allow(context).to receive(:postgresql_index_sql).with('custom db', query).and_return('')
  end

  def marker
    described_class::BPCHAR_REINDEX_MARKER
  end

  it 'repairs only databases with candidates and records completion after the rebuild' do
    expect(context).to receive(:stop_services).ordered
    expect(context).to receive(:start_services).with(['postgresql']).ordered
    expect(context).to receive(:postgresql_index_sql).with('foreman', "#{query}\n\\gexec\n").ordered do
      expect(File).not_to exist(marker)
    end

    context.postgresql_bpchar_maintenance

    expect(File.read(marker)).to eq("123\n")
    context.postgresql_bpchar_maintenance # The same cluster is skipped after success.
  end

  it 'does not stop services if no candidate indexes exist' do
    allow(context).to receive(:postgresql_index_sql).with('foreman', query).and_return('')

    context.postgresql_bpchar_maintenance

    expect(context).not_to have_received(:stop_services)
    expect(File.read(marker)).to eq("123\n")
  end

  %w[startup reindex].each do |failure|
    it "retries after #{failure} fails without depending on the major-upgrade state" do
      if failure == 'startup'
        allow(context).to receive(:start_services).and_raise('injected failure')
      else
        allow(context).to receive(:postgresql_index_sql).with('foreman', "#{query}\n\\gexec\n").and_raise('injected failure')
      end

      expect { context.postgresql_bpchar_maintenance }.to raise_error('injected failure')
      expect(File).not_to exist(marker)

      allow(context).to receive(:start_services).and_return(nil)
      allow(context).to receive(:postgresql_index_sql).with('foreman', "#{query}\n\\gexec\n").and_return('')
      context.postgresql_bpchar_maintenance
      expect(File.read(marker)).to eq("123\n")
    end
  end

  ['', "\n", " \n\t"].each do |suffix|
    it "recognizes completion with trailing whitespace #{suffix.inspect}" do
      content = "123#{suffix}"
      File.write(marker, content)

      context.postgresql_bpchar_maintenance

      expect(context).not_to have_received(:stop_services)
      expect(context).not_to have_received(:postgresql_index_sql).with('postgres', /SELECT datname/)
      expect(File.read(marker)).to eq(content)
    end
  end

  it 'does not reuse completion from a different cluster' do
    File.write(marker, 'old-cluster')
    allow(context).to receive(:postgresql_index_sql).with('foreman', "#{query}\n\\gexec\n").and_return('')

    context.postgresql_bpchar_maintenance

    expect(File.read(marker)).to eq("123\n")
  end

  [130_023, 150_019, 160_015, 170_000].each do |version|
    it "does not repair PostgreSQL #{version} before or outside the supported fixed releases" do
      allow(context).to receive(:postgresql_index_sql).with('postgres', /server_version_num/).and_return("#{version}|123\0")

      context.postgresql_bpchar_maintenance

      expect(context).not_to have_received(:stop_services)
      expect(File).not_to exist(marker)
    end
  end

  it 'supports the PostgreSQL 15 fix as well' do
    allow(context).to receive(:postgresql_index_sql).with('postgres', /server_version_num/).and_return("150020|123\0")
    allow(context).to receive(:postgresql_index_sql).with('foreman', "#{query}\n\\gexec\n").and_return('')

    context.postgresql_bpchar_maintenance

    expect(File.read(marker)).to eq("123\n")
  end

  describe '#postgresql_index_sql' do
    before { allow(context).to receive(:log_and_say) }

    it 'separates diagnostics and passes a literal database name without a login shell' do
      allow(context).to receive(:postgresql_index_sql).and_call_original
      database = "db' name=1\nnext"
      status = instance_double(Process::Status, success?: true)
      expect(Open3).to receive(:capture3).with(
        'runuser', '-u', 'postgres', '--', 'env', '-i', 'PATH=/usr/bin:/usr/sbin', "PGDATABASE=#{database}",
        'psql', '-X', '-q', '-A', '-t', '-0', '--no-password', '--set=ON_ERROR_STOP=1', stdin_data: 'SELECT 1;'
      ).and_return(["literal\0", "warning\n", status])

      expect(context.postgresql_index_sql(database, 'SELECT 1;')).to eq("literal\0")
      expect(context).to have_received(:log_and_say).with(:debug, 'warning', false, true)
    end

    it 'fails closed on a psql error' do
      allow(context).to receive(:postgresql_index_sql).and_call_original
      status = instance_double(Process::Status, success?: false)
      allow(Open3).to receive(:capture3).and_return(['', 'error', status])
      expect(context).to receive(:fail_and_exit).with(/failed in "foreman".*rerun the installer/).and_raise(SystemExit)
      expect { context.postgresql_index_sql('foreman', 'SELECT 1;') }.to raise_error(SystemExit)
    end
  end
end
