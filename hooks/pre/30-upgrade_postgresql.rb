if local_postgresql?
  upgrade_needed = os_needs_postgresql_upgrade?
  reindex_pending = el9? && postgresql_bpchar_reindex_pending?

  if upgrade_needed || reindex_pending
    if !app_value(:noop)
      postgresql_upgrade(16)
    elsif upgrade_needed
      logger.notice("Would upgrade PostgreSQL from #{current_version} to 16 (noop)")
    else
      logger.notice('Would retry post-upgrade PostgreSQL maintenance (noop)')
    end
  end
end
