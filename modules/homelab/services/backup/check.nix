{ config, lib, ... }:
let
  host = config.flake.nixosConfigurations.HomeLab-CI.config;
  hmUsers = host.home-manager.users;
  inherit (config.flake.lib.checks) mkCheck mkSystemdCheck;
  backrestUser = "backrest";
  inherit (config.flake.lib.backup)
    jobsOf
    mkPostgresRestoreScript
    mkSqliteDumpScript
    mkSqliteRestoreScript
    restoreStopContainers
    ;

  backupFailures =
    # --- backup-restore ------------------------------------------------------
    # backup-restore stops the containers that use a job's data. They are found
    # from the containers' mounts and Requires, so a job that matches none would
    # be restored under a running service.
    lib.concatMap (
      j:
      let
        inherit (j.hm.services.podman) containers;
        dbContainer =
          let
            db = j.job.db;
          in
          if db != null && db.container != null then db.container.name else null;
      in
      lib.optional (
        restoreStopContainers j.hm j.name j.job == [ ]
      ) "backup job ${j.name} (${j.user}): no podman container of ${j.user} mounts its data or Requires its database container, backup-restore would stop nothing"
      ++ lib.optional (
        dbContainer != null && !lib.hasAttr dbContainer containers
      ) "backup job ${j.name} (${j.user}): its database container ${dbContainer} is not in services.podman.containers"
    ) (jobsOf host)
    # --- append-only gateway -------------------------------------------------
    # The point of the gateway is that no service user holds the storage
    # credentials, and that each job's socket is reachable by its own group
    # only. Neither shows up as a failing unit, so check both.
    ++ lib.concatLists (
      lib.mapAttrsToList (
        user: h:
        lib.optional ((h.programs.rclone.remotes or { }) != { })
          "home-manager.users.${user} defines rclone remotes (${toString (lib.attrNames h.programs.rclone.remotes)}): it would hold storage credentials, use the backup gateway"
        ++ lib.concatLists (
          lib.mapAttrsToList (
            job: j:
            lib.concatMap (
              provider:
              let
                id = "${job}-${provider}";
                socket = host.systemd.sockets."backup-gateway-${id}" or null;
                group = host.users.users.${user}.group;
              in
              if socket == null then
                [ "backup job ${job} (${user}) has no systemd.sockets.backup-gateway-${id}" ]
              else
                lib.optional (
                  socket.socketConfig.SocketGroup != group
                ) "backup-gateway-${id} socket group is ${socket.socketConfig.SocketGroup}, expected ${group}"
                ++ lib.optional (
                  socket.socketConfig.SocketMode != "0660"
                ) "backup-gateway-${id} socket mode is ${socket.socketConfig.SocketMode}, expected 0660"
                ++ lib.optional (
                  !lib.elem group (host.users.users.${backrestUser}.extraGroups or [ ])
                ) "users.users.${backrestUser} is not in group ${group}, so Backrest cannot reach the ${id} socket"
            ) j.providers
          ) (h.services.backup.jobs or { })
        )
      ) hmUsers
    )
    ++ map (g: "users.users.${backrestUser}.extraGroups: group '${g}' is not defined in users.groups") (
      lib.filter (g: !lib.elem g (lib.attrNames host.users.groups)) (
        host.users.users.${backrestUser}.extraGroups or [ ]
      )
    )
    # --- user units ----------------------------------------------------------
    # The jobs are systemd user units of each service user, so `systemctl
    # list-timers` as root does not show them. A failed dump must not stop its
    # backup (Wants, not Requires: with Requires the restic unit never fails, so
    # its OnFailure alert never fires) and has to alert on its own.
    ++ lib.concatLists (
      lib.mapAttrsToList (
        user: h:
        lib.concatLists (
          lib.mapAttrsToList (
            job: j:
            let
              dump = lib.optionalString (j.db != null) "${j.db.type}-dump-${job}";
            in
            lib.concatMap (
              provider:
              let
                unit = "restic-backups-${job}-${provider}";
                unitCfg = h.systemd.user.services.${unit}.Unit or { };
              in
              lib.optional (
                !lib.hasAttr unit h.systemd.user.timers
              ) "${user}: no systemd user timer ${unit}.timer"
              ++ lib.optional (
                !lib.hasAttr unit h.systemd.user.services
              ) "${user}: no systemd user service ${unit}.service"
              ++ lib.optionals (j.db != null) (
                lib.optional (
                  !lib.elem "${dump}.service" (unitCfg.Wants or [ ])
                ) "${user}: ${unit}.service does not Want ${dump}.service"
                ++ lib.optional (
                  !lib.elem "${dump}.service" (unitCfg.After or [ ])
                ) "${user}: ${unit}.service does not start After ${dump}.service"
                ++
                  lib.optional (lib.elem "${dump}.service" (unitCfg.Requires or [ ]))
                    "${user}: ${unit}.service Requires ${dump}.service, a failed dump would skip the backup without an alert"
              )
            ) j.providers
            ++ lib.optional (
              j.db != null
              && h.services.backup.notify.enable
              && !lib.any (lib.hasPrefix "backup-notify@dump-failure.") (
                h.systemd.user.services.${dump}.Unit.OnFailure or [ ]
              )
            ) "${user}: ${dump}.service has no backup-notify@dump-failure OnFailure alert"
          ) (h.services.backup.jobs or { })
        )
      ) hmUsers
    );
in
{
  perSystem =
    { pkgs, ... }:
    {
      checks = {
        "homelab/backup" = mkCheck pkgs "homelab/backup" backupFailures;

        # Runs the dump script the job-ops backup uses (paths aside). It runs
        # twice because the second run used to fail on what the first left behind,
        # and the first one used to leave an empty dump.
        "homelab/backup-sqlite-dump" =
          let
            script = mkSqliteDumpScript pkgs "test" {
              dbPath = "app.db";
              backupDir = "dumps";
              filename = "test_dump.db.gz";
              compressionLevel = 6;
            };
          in
          pkgs.runCommand "homelab-backup-sqlite-dump"
            {
              nativeBuildInputs = [
                pkgs.sqlite
                pkgs.gzip
              ];
            }
            ''
              set -euo pipefail
              sqlite3 app.db 'create table t (x integer); insert into t values (42);'
              ${script}
              ${script}
              test "$(ls -A dumps)" = test_dump.db.gz
              gzip -dc dumps/test_dump.db.gz > restored.db
              test "$(sqlite3 restored.db 'select x from t')" = 42
              touch $out
            '';
      }
      // {
        # Puts a dump back the way backup-restore does: over a live database with
        # a WAL and a SHM file in the way, then with no database left, then with a
        # dump that is not a database. --check, which backup-restore runs before it
        # stops anything, accepts the good dump and refuses the others.
        "homelab/backup-restore-sqlite" =
          let
            dump = mkSqliteDumpScript pkgs "test" {
              dbPath = "app.db";
              backupDir = "dumps";
              filename = "test_dump.db.gz";
              compressionLevel = 6;
            };
            restore = lib.getExe (mkSqliteRestoreScript pkgs);
          in
          pkgs.runCommand "homelab-backup-restore-sqlite" { nativeBuildInputs = [ pkgs.sqlite ]; } ''
            set -euo pipefail
            sqlite3 app.db 'create table t (x integer); insert into t values (42);'
            ${dump}
            # What happened after the dump, and the WAL and SHM a container would hold open.
            sqlite3 app.db 'insert into t values (43);'
            echo stale-wal > app.db-wal
            echo stale-shm > app.db-shm

            ${restore} dumps/test_dump.db.gz app.db safety
            # Look at the files before opening a database: SQLite drops a WAL it
            # does not recognise.
            test -e app.db-wal
            test ! -s app.db-wal
            test -e app.db-shm
            test ! -s app.db-shm
            test "$(cat safety/app.db-wal)" = stale-wal
            test "$(cat safety/app.db-shm)" = stale-shm
            test "$(sqlite3 app.db 'select group_concat(x) from t')" = 42
            test "$(sqlite3 safety/app.db 'select count(*) from t')" = 2

            rm app.db app.db-wal app.db-shm
            ${restore} dumps/test_dump.db.gz app.db safety-empty "$(id -un)"
            test "$(sqlite3 app.db 'select x from t')" = 42

            echo junk | gzip > bad.db.gz
            if ${restore} bad.db.gz app.db safety-bad 2> /dev/null; then
              echo "a dump that is not a database was restored" >&2
              exit 1
            fi
            test "$(sqlite3 app.db 'select x from t')" = 42
            test ! -e safety-bad

            ${restore} --check dumps/test_dump.db.gz
            echo not-gzip > raw.gz
            for bad in bad.db.gz raw.gz; do
              if ${restore} --check "$bad" 2> /dev/null; then
                echo "--check accepted $bad" >&2
                exit 1
              fi
            done
            touch $out
          '';

        # Replays a pg_dumpall --clean dump into a cluster that already has the
        # roles and databases, the way backup-restore does into a container, and
        # into one that lacks them. The dumps made before --if-exists was added
        # fail to drop what is not there, which is not a reason to stop.
        "homelab/backup-restore-postgres" =
          let
            restore = lib.getExe (mkPostgresRestoreScript pkgs);
          in
          pkgs.runCommand "homelab-backup-restore-postgres" { nativeBuildInputs = [ pkgs.postgresql ]; } ''
            set -euo pipefail
            export PGHOST=$PWD/sock PGUSER=postgres
            mkdir sock
            initdb -D data --auth=trust --username=postgres > /dev/null
            pg_ctl -D data -o "-k $PGHOST -c listen_addresses=" -w -l pg.log start > /dev/null
            psql -d postgres -q -c 'create role app login' -c 'create database appdb owner app'
            psql -d appdb -q -c 'create table t (x integer); insert into t values (42);'
            pg_dumpall --clean | gzip > dump.sql.gz
            pg_dumpall --clean --if-exists | gzip > dump-if-exists.sql.gz
            psql -d appdb -q -c 'insert into t values (43);'

            ${restore} dump.sql.gz psql -d postgres
            test "$(psql -d appdb -Atc 'select count(*) from t')" = 1
            test "$(psql -d appdb -Atc 'select x from t')" = 42

            for dump in dump.sql.gz dump-if-exists.sql.gz; do
              psql -d postgres -q -c 'drop database appdb' -c 'drop role app'
              ${restore} "$dump" psql -d postgres
              test "$(psql -d appdb -Atc 'select x from t')" = 42
            done

            # An error that is not one of the expected ones is reported with exit 3.
            echo 'select * from missing_table;' | gzip > bad.sql.gz
            status=0
            ${restore} bad.sql.gz psql -d postgres 2> bad.err || status=$?
            test "$status" = 3
            grep -q missing_table bad.err

            pg_ctl -D data -m fast stop > /dev/null
            touch $out
          '';
      }
      // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "aarch64-linux") {
        # Builds backup-run and backup-restore, which runs shellcheck on them.
        "homelab/backup-commands" =
          pkgs.runCommand "homelab-backup-commands"
            {
              commands = lib.filter (p: lib.elem (lib.getName p) [
                "backup-run"
                "backup-restore"
              ]) host.environment.systemPackages;
            }
            ''
              test "$(echo $commands | wc -w)" = 2
              touch $out
            '';

        "homelab/validate-systemd-backrest" = mkSystemdCheck host pkgs "homelab/validate-systemd-backrest" [
          "backrest.service"
        ];
        "homelab/validate-systemd-backup-gateway" =
          mkSystemdCheck host pkgs "homelab/validate-systemd-backup-gateway"
            (
              lib.concatMap (n: [
                "${n}.service"
                "${n}.socket"
              ]) (lib.filter (n: lib.hasPrefix "backup-gateway-" n) (lib.attrNames host.systemd.sockets))
              ++ map (n: "${n}.service") (
                lib.filter (n: lib.hasPrefix "backup-prune-" n) (lib.attrNames host.systemd.services)
              )
              ++ map (n: "${n}.timer") (
                lib.filter (n: lib.hasPrefix "backup-prune-" n) (lib.attrNames host.systemd.timers)
              )
            );
      };
    };
}
