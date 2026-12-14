require 'spec_helper'
require 'kafo/hook_context'
require_relative '../hooks/boot/01-kafo-hook-extensions'
require_relative '../hooks/boot/07-postgresql-index-maintenance'

describe 'PostgreSQL index maintenance pre hook' do
  let(:logger) { instance_double(Kafo::Logger, notice: nil) }
  let(:context) { Kafo::HookContext.new(nil, logger) }
  let(:hook) { File.read(File.expand_path('../hooks/pre/31-postgresql-index-maintenance.rb', __dir__)) }
  let(:cluster) { { port: 5433, host: '/run/postgresql', service: 'postgresql@17-managed' } }

  before do
    allow(context).to receive_messages(local_postgresql?: true, start_services: nil)
    allow(context).to receive(:postgresql_maintenance_cluster).and_return(cluster)
    allow(context).to receive(:app_value).with(:noop).and_return(false)
    allow(context).to receive(:postgresql_bpchar_maintenance)
  end

  it 'reaches maintenance on an existing local installation without invoking pg_upgrade' do
    context.instance_eval(hook)
    expect(context).to have_received(:start_services).with(['postgresql@17-managed'])
    expect(context).to have_received(:postgresql_bpchar_maintenance).with(cluster)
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

  it 'skips an existing installer installation without an initialized managed cluster' do
    allow(context).to receive(:new_install?).and_return(false)
    allow(context).to receive(:postgresql_maintenance_cluster).and_return(nil)
    context.instance_eval(hook)
    expect(context).not_to have_received(:postgresql_bpchar_maintenance)
    expect(context).not_to have_received(:start_services)
  end

  it 'can repair an initialized cluster even before the first successful installer run' do
    allow(context).to receive(:new_install?).and_return(true)
    context.instance_eval(hook)
    expect(context).to have_received(:postgresql_bpchar_maintenance).with(cluster)
  end

  it 'does not run maintenance when PostgreSQL cannot start' do
    allow(context).to receive(:start_services).with(['postgresql@17-managed']).and_raise('startup failed')
    expect { context.instance_eval(hook) }.to raise_error('startup failed')
    expect(context).not_to have_received(:postgresql_bpchar_maintenance)
  end
end
