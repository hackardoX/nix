{ config, lib, ... }:
let
  host = config.flake.nixosConfigurations.HomeLab-CI.config;
  hmUsers = host.home-manager.users;
  inherit (config.flake.lib.checks) mkCheck mkSystemdCheck;
  backrestUser = "backrest";
  backupRepos = config.flake.meta.backup.repos;

  backupFailures =
    lib.concatLists (
      lib.mapAttrsToList (
        user: h:
        lib.concatLists (
          lib.mapAttrsToList (
            job: _:
            lib.optional (
              !lib.hasAttr job backupRepos
            ) "home-manager.users.${user}.services.backup.jobs.${job} has no flake.meta.backup.repos.${job}"
          ) (h.services.backup.jobs or { })
        )
      ) hmUsers
    )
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
            job: _:
            let
              socket = host.systemd.sockets."backup-gateway-${job}" or null;
              group = host.users.users.${user}.group;
            in
            if socket == null then
              [ "backup job ${job} (${user}) has no systemd.sockets.backup-gateway-${job}" ]
            else
              lib.optional (
                socket.socketConfig.SocketGroup != group
              ) "backup-gateway-${job} socket group is ${socket.socketConfig.SocketGroup}, expected ${group}"
              ++ lib.optional (
                socket.socketConfig.SocketMode != "0660"
              ) "backup-gateway-${job} socket mode is ${socket.socketConfig.SocketMode}, expected 0660"
              ++ lib.optional (
                !lib.elem group (host.users.users.${backrestUser}.extraGroups or [ ])
              ) "users.users.${backrestUser} is not in group ${group}, so Backrest cannot reach the ${job} socket"
          ) (h.services.backup.jobs or { })
        )
      ) hmUsers
    )
    ++ lib.concatLists (
      lib.mapAttrsToList (
        repo: r:
        lib.optional (r.uri != "rest:http+unix://${host.services.backup-gateway.socketDir}/${repo}.sock:/")
          "flake.meta.backup.repos.${repo}.uri is ${r.uri}, expected the ${host.services.backup-gateway.socketDir}/${repo}.sock gateway socket"
      ) backupRepos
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
            script = config.flake.lib.backup.mkSqliteDumpScript pkgs "test" {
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
      // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "aarch64-linux") {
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
