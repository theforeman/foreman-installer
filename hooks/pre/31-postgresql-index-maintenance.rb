# Major upgrades finish in 30-upgrade_postgresql. This hook also covers minor
# updates and retries, even when there is no major upgrade left to perform.
if local_postgresql? && (el9? || el10?) && File.exist?('/var/lib/pgsql/data/PG_VERSION')
  if app_value(:noop)
    logger.notice('Would check PostgreSQL bpchar index maintenance (noop)')
  else
    start_services(['postgresql'])
    postgresql_bpchar_maintenance
  end
end
