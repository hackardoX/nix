# Backrest Dashboard (Restic Web UI)

Web UI for browsing Restic backup repositories managed by the backup module.

## Configuration

The dashboard is automatically configured when the homelab module is imported. It provides a web interface at the configured backup hostname (e.g., `backup.homelab4.fun`).

## Features

- Browse the backup repositories, one per backup job. They are generated from
  `services.backup.jobs`, so a new job shows up without any change here
- View backup history and metadata
- Restore single files into `/var/lib/backrest/` only: the unit cannot write
  anywhere else (besides its own state, see Notes). To put a whole service back
  (stop it, restore files and the database, start it) use `backup-restore`, see
  the backup module
- Auth: disabled by default (adjust in config if needed)

## Dependencies

- `backup` module (for backup jobs)
- `backup-gateway` module (append-only sockets to the storage; Backrest reaches the
  repositories through them, so it cannot delete backups, and its prune/forget
  actions are refused. Retention is applied by the weekly `backup-prune-<job>` units)
- `backrest` package from nixpkgs

## Notes

The Backrest service listens on localhost and is proxied through Caddy with auth protection.

State:

- Databases and logs: `/var/lib/data/backrest` (`BACKREST_DATA`, persistent mount).
- Config: `/var/lib/backrest/config` (persisted). It is regenerated on every
  start, but the guid Backrest records for a repository it has initialised is
  kept. With it Backrest skips probing the repository at startup, which times
  out (60 s per repository) when a gateway is slow. A new job, or a job whose
  socket path changes, is probed again on the next start.
