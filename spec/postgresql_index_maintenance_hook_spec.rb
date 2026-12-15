require 'spec_helper'
require 'kafo/hook_context'
require_relative '../hooks/boot/07-postgresql-index-maintenance'

describe 'PostgreSQL index maintenance pre hook' do
  let(:logger) { instance_double(Kafo::Logger, notice: nil) }
  let(:context) { Kafo::HookContext.new(nil, logger) }
  let(:hook) { File.read(File.expand_path('../hooks/pre/31-postgresql-index-maintenance.rb', __dir__)) }

  before do
    allow(context).to receive_messages(local_postgresql?: true, el9?: true, el10?: false, start_services: nil)
    allow(context).to receive(:app_value).with(:noop).and_return(false)
    allow(File).to receive(:exist?).with('/var/lib/pgsql/data/PG_VERSION').and_return(true)
    allow(context).to receive(:postgresql_bpchar_maintenance)
  end

  it 'also reaches maintenance on EL10 without invoking pg_upgrade' do
    allow(context).to receive_messages(el9?: false, el10?: true)
    context.instance_eval(hook)
    expect(context).to have_received(:postgresql_bpchar_maintenance)
  end

  it 'does not start PostgreSQL or write state in noop mode' do
    allow(context).to receive(:app_value).with(:noop).and_return(true)
    context.instance_eval(hook)
    expect(context).not_to have_received(:start_services)
    expect(context).not_to have_received(:postgresql_bpchar_maintenance)
  end

  it 'skips external databases' do
    allow(context).to receive(:local_postgresql?).and_return(false)
    context.instance_eval(hook)
    expect(context).not_to have_received(:postgresql_bpchar_maintenance)
  end

  it 'skips a fresh installation without a PostgreSQL cluster' do
    allow(File).to receive(:exist?).with('/var/lib/pgsql/data/PG_VERSION').and_return(false)
    context.instance_eval(hook)
    expect(context).not_to have_received(:postgresql_bpchar_maintenance)
  end
end
