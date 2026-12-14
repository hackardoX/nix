{ lib, config, ... }:
{
  flake.modules.nixos.backup =
    { config, ... }:
    let
      hmUsers = config.home-manager.users or { };
      pgInstances = lib.concatLists (
        lib.mapAttrsToList (
          userName: userCfg:
          let
            instances = userCfg.services.postgresql-dump.instances or { };
          in
          lib.mapAttrsToList (_: instanceCfg: {
            user = userName;
            inherit (instanceCfg) backupDir;
          }) instances
        ) hmUsers
      );
      sqliteInstances = lib.concatLists (
        lib.mapAttrsToList (
          userName: userCfg:
          let
            instances = userCfg.services.sqlite-dump.instances or { };
          in
          lib.mapAttrsToList (_: instanceCfg: {
            user = userName;
            inherit (instanceCfg) backupDir;
          }) instances
        ) hmUsers
      );
      allInstances = pgInstances ++ sqliteInstances;
    in
    {
      config = lib.mkIf (allInstances != [ ]) {
        systemd.tmpfiles.rules = lib.flatten (
          map (instance: [
            "d /var/lib/backups 0755 root root - -"
            "d ${dirOf instance.backupDir} 0750 ${instance.user} ${instance.user} - -"
            "d ${instance.backupDir} 0750 ${instance.user} ${instance.user} - -"
          ]) allInstances
        );
      };
    };

  flake.modules.homeManager.backup =
    hmArgs:
    let
      cfg = hmArgs.config.services.backup;
      # Set by the backup-gateway NixOS module. When present, repositories are
      # reached through its append-only sockets and this user holds no storage
      # credentials; pruning is done by the gateway's own job.
      gatewaySocketDir = (hmArgs.osConfig or { }).services.backup-gateway.socketDir or null;
      gatewayProviders = (hmArgs.osConfig or { }).services.backup-gateway.providers or null;
      # Backrest attributes a snapshot to a plan and an instance by the tags
      # plan:<id> and created-by:<instance>. Without them the snapshot shows up
      # as _unassociated_. The instance must equal the one in Backrest's config
      # (modules/homelab/services/backup).
      instanceId = (hmArgs.osConfig or { }).networking.hostName or "host";
      rcloneRemotes = hmArgs.config.programs.rclone.remotes or { };
      dbOptions = config.flake.lib.types.backup.db;

      # The segments of a path with "." and ".." resolved, so that paths are
      # compared by where they point. Lexical: symlinks are not followed.
      pathSegments =
        path:
        lib.foldl' (
          acc: seg:
          if seg == "" || seg == "." then
            acc
          else if seg == ".." then
            lib.optionals (acc != [ ]) (lib.init acc)
          else
            acc ++ [ seg ]
        ) [ ] (lib.splitString "/" path);
      isWithin =
        outer: inner:
        let
          outerSegments = pathSegments outer;
        in
        lib.take (lib.length outerSegments) (pathSegments inner) == outerSegments;

      inherit (config.flake.lib.backup) retentionPresets;

      scheduleMap = {
        hourly = "hourly";
        daily = "daily";
        weekly = "weekly";
      };

      mkBackupName = jobName: provider: "${jobName}-${provider}";

      mkResticBackup =
        jobName: jobCfg: provider:
        let
          destination = if jobCfg.destination != null then jobCfg.destination else jobName;
          hasDb = jobCfg.db != null;
          dumpPath =
            if hasDb then
              if jobCfg.db.type == "postgresql" then
                hmArgs.config.services.postgresql-dump.instances.${jobName}.outputPath
              else
                hmArgs.config.services.sqlite-dump.instances.${jobName}.outputPath
            else
              null;
        in
        {
          repository =
            if gatewaySocketDir != null then
              "rest:http+unix://${gatewaySocketDir}/${mkBackupName jobName provider}.sock:/"
            else
              "rclone:${provider}:backup/${destination}";
          passwordFile = jobCfg.encryptionKey;
          paths = if hasDb then jobCfg.paths ++ [ dumpPath ] else jobCfg.paths;
          initialize = true;
          extraBackupArgs = [
            "--tag"
            "plan:${jobName}"
            "--tag"
            "created-by:${instanceId}"
          ];
          runCheck = true;
          # --read-data would download the whole repository on every run. A
          # random subset of 2G bounds that. Restic does not promise that random
          # subsets cover every pack over time.
          checkOpts = [ "--read-data-subset=2G" ];
          # An append-only repository cannot be pruned from here.
          pruneOpts = if gatewaySocketDir != null then [ ] else retentionPresets.${jobCfg.retention};
          timerConfig = {
            OnCalendar = scheduleMap.${jobCfg.schedule};
            # Spreads the jobs, which would all start at 00:00 otherwise.
            RandomizedDelaySec = "15m";
            Persistent = true;
          };
        };
    in
    {
      imports = [
        config.flake.modules.homeManager.rclone
      ];

      options.services.backup = {
        jobs = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                paths = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  description = "Paths to backup";
                };

                schedule = lib.mkOption {
                  type = lib.types.enum [
                    "hourly"
                    "daily"
                    "weekly"
                  ];
                  default = "daily";
                  description = "Backup schedule";
                };

                retention = lib.mkOption {
                  type = lib.types.enum [
                    "short"
                    "standard"
                    "extended"
                  ];
                  default = "standard";
                  description = "Retention preset for backup snapshots";
                };

                providers = lib.mkOption {
                  type = lib.types.nullOr (lib.types.listOf lib.types.str);
                  default = builtins.attrNames rcloneRemotes;
                  description = "List of rclone remotes to backup to.";
                };

                destination = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "Destination folder on provider. If null, uses job name.";
                };

                encryptionKey = lib.mkOption {
                  type = lib.types.path;
                  description = "Path to file containing the restic repository encryption key";
                };

                db = lib.mkOption {
                  type = lib.types.nullOr dbOptions;
                  default = null;
                  description = "Database configuration for automatic pre-backup dump";
                };
              };
            }
          );
          default = { };
          description = "Backup jobs to configure";
        };
      };

      config = lib.mkIf (cfg.jobs != { }) {
        assertions = lib.flatten (
          lib.mapAttrsToList (name: job: [
            {
              assertion = job.encryptionKey != null;
              message = "backup: job '${name}' has no encryptionKey set";
            }
            {
              # The dump covers the database. A raw copy in the snapshot could be
              # torn, and backup restore puts the database back from the dump
              # only, so a file restore over it would lose the old one.
              assertion =
                job.db == null
                || job.db.type != "sqlite"
                || job.db.dbPath == null
                || !lib.any (p: isWithin p job.db.dbPath) job.paths;
              message = "backup: job '${name}' backs up its SQLite database ${toString job.db.dbPath} through paths, the dump already covers it: list the paths around the database instead";
            }
            {
              assertion = lib.all (lib.hasPrefix "/") job.paths;
              message = "backup: job '${name}' has a relative path in paths (${lib.concatStringsSep ", " job.paths}), use absolute paths";
            }
            {
              assertion = gatewayProviders == null || lib.all (p: lib.elem p gatewayProviders) job.providers;
              message = "backup: job '${name}' names providers the backup gateway does not serve (${lib.concatStringsSep ", " (lib.subtractLists gatewayProviders job.providers)}), it serves ${lib.concatStringsSep ", " gatewayProviders}";
            }
          ]) cfg.jobs
        );

        services.restic = {
          enable = cfg.jobs != { };
          backups = lib.concatMapAttrs (
            jobName: jobCfg:
            lib.listToAttrs (
              map (provider: {
                name = mkBackupName jobName provider;
                value = mkResticBackup jobName jobCfg provider;
              }) jobCfg.providers
            )
          ) cfg.jobs;
        };

        services.postgresql-dump.instances = lib.mapAttrs (_: jobCfg: {
          inherit (jobCfg.db)
            type
            user
            container
            ;
        }) (lib.filterAttrs (_: jobCfg: jobCfg.db != null && jobCfg.db.type == "postgresql") cfg.jobs);

        services.sqlite-dump.instances = lib.mapAttrs (_: jobCfg: {
          inherit (jobCfg.db)
            type
            dbPath
            compressionLevel
            ;
        }) (lib.filterAttrs (_: jobCfg: jobCfg.db != null && jobCfg.db.type == "sqlite") cfg.jobs);

        systemd.user.services = lib.concatMapAttrs (
          name: jobCfg:
          let
            dumpServiceName = "${jobCfg.db.type}-dump-${name}";
          in
          builtins.listToAttrs (
            map (provider: {
              name = "restic-backups-${mkBackupName name provider}";
              value = {
                # Wants, not Requires: a failed dump must not skip the backup, and
                # with Requires the restic unit would never fail, so its OnFailure
                # alert would not fire. A failed dump has its own alert.
                Unit = {
                  After = [ "${dumpServiceName}.service" ];
                  Wants = [ "${dumpServiceName}.service" ];
                };
              };
            }) jobCfg.providers
          )
        ) (lib.filterAttrs (_: jobCfg: jobCfg.db != null) cfg.jobs);
      };
    };
}
