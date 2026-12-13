# Backup Module (Restic)

Automated encrypted backups using restic.

## Usage

```nix
services.backup.jobs.immich = {
  paths = [ "/var/lib/immich/photos" ];
  schedule = "daily";       # hourly, daily, weekly (default: daily)
  retention = "standard";   # short, standard, extended (default: standard)
  providers = [ "koofr" "proton-drive" ];  # default: all defined rclone remotes
  destination = "immich";   # default: job name
  encryptionKey = osConfig.sops.secrets."immich/backup_encryption_key".path;
};
```

This creates, as systemd **user** units of the user that declares the job (so
`systemctl list-timers` as root does not show them):

- `restic-backups-immich-<provider>.service` and `.timer`, one pair per provider
- Repository: `<provider>:backup/immich`, one per provider (reached through the
  gateway socket, see [below](#append-only-gateway-backup-gateway)). Each
  provider holds its own independent repository, so Backrest lists both.
- Integrity check: runs after each backup
- Snapshot tags `plan:immich` and `created-by:<hostname>`: Backrest groups
  snapshots under the plan and instance these name. A snapshot without them
  shows up as `_unassociated_`. Snapshots made before the tags existed stay
  there until retention removes them.

List a user's timers with `sudo systemctl --user --machine=immich@.host list-timers`.
The timer starts up to 15 minutes after the schedule, so the jobs do not all
start at once.

## Secret Convention

Each job's repository key is a sops secret named `<job>/backup_encryption_key`,
owned by the job's user and group, mode `0640`. Backrest reads it too: it gets a
repository and the job's group for every job on its own, so a job needs no other
wiring.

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
account passwords), so one compromised service can delete or overwrite every
repository. Importing `flake.modules.nixos.backup-gateway` on the host changes
that:

- For each job and provider, a socket-activated `backup-gateway-<job>-<provider>`
  unit serves `backup/<job>` of that provider to restic over
  `/run/backup-gateway/<job>-<provider>.sock`. It runs
  `rclone serve restic --append-only`: new files only, existing files cannot be
  overwritten, only locks can be deleted.
- The socket is `0660`, group = the job user's group, so a service reaches its
  own repositories and no other. The units get the provider's credentials
  through `LoadCredential`; service users no longer need them or the `rclone`
  group.
- Jobs then use `rest:http+unix://.../<job>-<provider>.sock:/`, and their own
  `forget` / prune is off, because the socket refuses it. The weekly
  `backup-prune-<job>-<provider>` timer applies the job's `retention` instead (it
  holds the provider's credentials and the repository key, in a sandboxed
  `DynamicUser` unit).
- Jobs may only name providers the gateway serves
  (`services.backup-gateway.providers`: `koofr` and `proton-drive`). A provider
  is defined in `gateway.nix` by its credentials and the rclone remote built
  from them.
- Every gateway and prune unit starts a fresh rclone, and so a fresh login. The
  Proton Drive session is not kept between starts.

This stops a compromised service. It does not stop root on the host.
A failed `backup-prune-<job>-<provider>` is not notified; check
`systemctl list-units 'backup-prune-*'`.

## Commands (`backup-commands`)

`flake.modules.nixos.backup-commands` puts two commands on the host. Both are
generated from `services.backup.jobs` and the containers of each job's user, so
a new job needs nothing. Run them as root.

```sh
backup-run <job|all>
```

Starts the job's scheduled backup unit as its user and waits for it. It is the
same unit the timer starts, so the dump, the ntfy alerts and the sandbox are the
same, and a manual run sends the same notifications. It prints the journal of the
run and exits non-zero when the unit failed. It does not start while a
`backup-restore` of the same job is running (both take a lock in `/run/lock`).

```sh
backup-restore <job>[:<provider>] list
backup-restore <job>[:<provider>] extract <dir> [snapshot]
backup-restore <job>[:<provider>] restore [snapshot] [--only files|db] [--dry-run] [--yes]
```

- `<job>:<provider>` (for example `immich:proton-drive`) picks the provider's
  repository. Without it `list` shows every provider, and `extract` and
  `restore` use the job's first provider.
- `list` shows the snapshots. It exits non-zero when a provider fails, after
  showing the others.
- `extract` restores a snapshot into `<dir>` and touches nothing else. This is
  the way to look at a backup. A directory it creates is private (`0700`); an
  existing one keeps its mode. Do not extract a large job such as Immich's photos.
- `restore` puts the job's data back. `snapshot` is an ID or `latest`. It prints
  what it will stop and overwrite, and asks first (`--yes` skips it, `--dry-run`
  stops there).

`restore` does this, in order:

1. Resolves the snapshot to one ID, used for everything below, so a backup that
   finishes meanwhile cannot give the database of one snapshot and the files of
   another. Takes the dump out of it and checks it: a SQLite dump must be a
   healthy database. Nothing is stopped yet, so a snapshot without a usable dump
   is refused here.
2. Takes the job's lock (`/run/lock/backup-<job>.lock`), which `backup-run` also
   takes, and holds it until the end.
3. Notes which of the units below are running, then stops the job's timer and
   refuses to go on if its backup is running or starting. The timer is given back
   in that case. Stopping the timer first means a backup cannot start between
   the look and the stop.
4. Stops the containers that use the job's data. These are the podman containers
   of the job's user that mount a host path overlapping the job's `paths` (or
   its SQLite file), or `Require` its database container. The database container
   keeps running. The `homelab/backup` check fails for a job that matches none.
5. Restores `paths` in place. Files that are not in the snapshot stay, and the
   parent directories keep their owner, mode and mtime (restic would reset them
   to the snapshot's). A job cannot list its own SQLite database in `paths`
   (an assertion refuses it): the dump covers it, and only the next step
   replaces the live file, keeping the old one.
6. Replaces the database.
   - SQLite: the old file, and its WAL and SHM, go to
     `/var/lib/backups/<job>/pre-restore-<time>/`. The WAL and SHM are then
     truncated, not removed, because job-ops bind-mounts them as single files.
   - PostgreSQL: the current state is dumped to the same directory first, then
     the dump is replayed with `psql` in the database container. A dump made by
     `pg_dumpall --clean --if-exists` recreates the databases it holds and
     leaves others alone, and always causes a few errors (for example for
     dropping the role it runs as). Those are not shown, nor are the errors for
     dropping a role or database that is not there, which the older dumps (made
     without `--if-exists`) give in a fresh cluster. Any other error is listed
     and ends the run with the services still stopped.
7. Starts again what was running before.

If a step fails after the services were stopped, they stay stopped and the
command prints how to start them.

The lock covers `backup-run` and `backup-restore`. A backup unit that someone
starts by hand with `systemctl` is not blocked, so do not start one during a
restore.

Restoring needs only read access, so it works through the append-only gateway.
Rehearse a job with `list`, `extract` and `--dry-run` before relying on
`restore`. Immich's own documentation restores a `pg_dump` into a fresh database
and rewrites `search_path`; a dump made with `pg_dumpall --clean` may need the
same, so rehearse Immich with extra care.
