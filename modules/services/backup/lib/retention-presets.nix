{
  # Shared with the append-only gateway, which does the pruning the backup
  # jobs cannot do (see backup-gateway).
  flake.lib.backup.retentionPresets = {
    short = [
      "--keep-daily 7"
      "--keep-weekly 4"
    ];
    standard = [
      "--keep-daily 7"
      "--keep-weekly 4"
      "--keep-monthly 3"
    ];
    extended = [
      "--keep-daily 7"
      "--keep-weekly 4"
      "--keep-monthly 6"
      "--keep-yearly 3"
    ];
  };
}
