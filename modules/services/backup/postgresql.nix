{ config, lib, ... }:
{
  flake.modules.homeManager.backup =
    hmArgs@{ pkgs, ... }:
    let
      cfg = hmArgs.config.services.postgresql-dump;
      inherit (config.flake.lib.backup) mkPostgresDumpScript;
      dbOptions = config.flake.lib.types.backup.db;
    in
    {
      options.services.postgresql-dump = {
        instances = lib.mkOption {
          type = lib.types.attrsOf dbOptions;
          default = { };
          description = "Database dump instances. Each instance creates a dump service run before its backup job.";
        };
      };

      config = lib.mkIf (cfg.instances != { }) {
        systemd.user.services = lib.mapAttrs' (
          name: instanceCfg:
          lib.nameValuePair "postgresql-dump-${name}" {
            Unit = {
              Description = "Dump postgreSQL database '${name}'";
            };
            Service = {
              Type = "oneshot";
              TimeoutStartSec = 3600;
              ExecStart = toString (mkPostgresDumpScript pkgs name instanceCfg);
            };
          }
        ) cfg.instances;
      };
    };
}
