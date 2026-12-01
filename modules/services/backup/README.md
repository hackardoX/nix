# Backup Module (Restic)

Automated encrypted backups using restic.

## Usage

```nix
services.backup.jobs.immich = {
  paths = [ "/var/lib/immich/photos" ];
  schedule = "daily";       # hourly, daily, weekly (default: daily)
  retention = "standard";   # short, standard, extended (default: standard)
  providers = [ "koofr" ];  # default: all defined rclone remotes
  destination = "immich";   # default: job name
  encryptionKey = osConfig.sops.secrets."immich/backup_encryption_key".path;
};
```

This creates, as systemd **user** units of the user that declares the job (so
`systemctl list-timers` as root does not show them):

- `restic-backups-immich-koofr.service` and `.timer`
- Repository: `koofr:backup/immich` (reached through the gateway socket, see
  [below](#append-only-gateway-backup-gateway))
- Integrity check: runs after each backup

List a user's timers with `sudo systemctl --user --machine=immich@.host list-timers`.
The timer starts up to 15 minutes after the schedule, so the jobs do not all
start at once.

## Secret Convention

Each job's repository key is a sops secret named `<job>/backup_encryption_key`,
owned by the job's user and group, mode `0640`. Backrest reads it too, so the
job also needs an entry in `flake.meta.backup.repos`; the `homelab/backup` check
fails without one.

## Retention Policy

`retention` selects a preset of `restic forget` options:

- `short`: 7 daily, 4 weekly
- `standard`: 7 daily, 4 weekly, 3 monthly
- `extended`: 7 daily, 4 weekly, 6 monthly, 3 yearly

With the gateway the repositories are append-only, so the jobs do not prune.
The weekly `backup-prune-<job>` unit applies the preset instead.

## Integrity Check

Runs `restic check --read-data-subset=2G` after each backup: a random subset of
at most 2G of the pack files is read back. A full `--read-data` would download
the whole repository on every run.

## Notifications

A job sends an ntfy notification when it succeeds or fails
(`services.backup.notify`).

## Database Dumps

Backup jobs can dump a database before each backup, PostgreSQL or SQLite:

```nix
services.backup.jobs.immich = {
  paths = [ "/var/lib/immich/photos" ];
  db = {
    type = "postgresql";               # or "sqlite"
    user = "postgres";                 # database superuser (default: postgres)
    passwordFile = null;               # optional path to a password file
    container = {                      # optional, null = local pg_dumpall
      type = "podman";                 # or "docker"
      name = "immich-db";
    };
  };
};

services.backup.jobs.job-ops.db = {
  type = "sqlite";
  dbPath = "/var/lib/data/job-ops/jobs.db";
};
```

This automatically:

- Creates a `postgresql-dump-<job>.service` or `sqlite-dump-<job>.service` (a
  oneshot dump service, no timer of its own)
- Adds the dump file to the job's `paths`
- Orders the restic service `After` the dump service and `Wants` it, so every backup
  starts with a fresh dump

Because the restic service uses `Wants` (not `Requires`), a failed dump does **not**
prevent the backup from running: restic proceeds with the previous dump file. The
failed dump sends its own ntfy alert (`Backup dump FAILED`), because the restic
unit does not fail.

The dump file is written atomically to `/var/lib/backups/<job>/db/<job>_dump.sql.gz`
(`<job>_dump.db.gz` for SQLite).

## Append-only gateway (`backup-gateway`)

By default every user with a backup job holds the storage credentials (the
Koofr password), so one compromised service can delete or overwrite every
repository. Importing `flake.modules.nixos.backup-gateway` on the host changes
that:

- For each job, a socket-activated `backup-gateway-<job>` unit serves
  `koofr:backup/<job>` to restic over `/run/backup-gateway/<job>.sock`
  (`rclone serve restic --append-only`: new files only, existing files cannot be
  overwritten, only locks can be deleted).
- The socket is `0660`, group = the job user's group, so a service reaches its
  own repository and no other. The units get the Koofr password through
  `LoadCredential`; service users no longer need it or the `rclone` group.
- Jobs then use `rest:http+unix://.../<job>.sock:/`, and their own `forget` /
  prune is off, because the socket refuses it. The weekly `backup-prune-<job>`
  timer applies the job's `retention` instead (it holds the Koofr password and
  the repository key, in a sandboxed `DynamicUser` unit).
- Jobs must use `providers = [ "koofr" ]`.

This stops a compromised service. It does not stop root on the host.
A failed `backup-prune-<job>` is not notified; check
`systemctl list-units 'backup-prune-*'`.
