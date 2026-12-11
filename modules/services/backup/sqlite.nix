{ config, lib, ... }:
{
  flake.modules.homeManager.backup =
    hmArgs@{ pkgs, ... }:
    let
      cfg = hmArgs.config.services.sqlite-dump;
      inherit (config.flake.lib.backup) mkSqliteDumpScript;
      dbOptions = config.flake.lib.types.backup.db;
    in
    {
      options.services.sqlite-dump = {
        instances = lib.mkOption {
          type = lib.types.attrsOf dbOptions;
          default = { };
          description = "SQLite database dump instances. Each instance creates a dump service run before its backup job.";
        };
      };

      config = lib.mkIf (cfg.instances != { }) {
        systemd.user.services = lib.mapAttrs' (
          name: instanceCfg:
          lib.nameValuePair "sqlite-dump-${name}" {
            Unit = {
              Description = "Dump SQLite database '${name}'";
            };
            Service = {
              Type = "oneshot";
              TimeoutStartSec = 3600;
              ExecStart = toString (mkSqliteDumpScript pkgs name instanceCfg);
            };
          }
        ) cfg.instances;
      };
    };
}
