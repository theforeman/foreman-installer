# Major upgrades finish in 30-upgrade_postgresql. This hook also covers minor
# updates and retries, even when there is no major upgrade left to perform.
if local_postgresql? && (cluster = postgresql_maintenance_cluster)
  if app_value(:noop)
    logger.notice("Would check PostgreSQL bpchar index maintenance on port #{cluster[:port]} (noop)")
  else
    start_services([cluster[:service]])
    postgresql_bpchar_maintenance(cluster)
  end
end
