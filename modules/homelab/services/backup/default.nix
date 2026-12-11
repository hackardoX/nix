{ config, lib, ... }:
let
  inherit (config.flake.lib.backup) jobsOf;

  backrestUid = 920;
  backrestGid = 920;
  backrestUser = "backrest";
  backrestGroup = "backrest";
  backrestDataDir = "/var/lib/backrest";
  backrestConfigDir = "/var/lib/backrest/config";
  backrestCacheDir = "/var/lib/backrest/cache";

  hosts = config.flake.meta.reverse-proxy.hosts;
  backrestPort = config.flake.meta.reverse-proxy.ports.backup;
in
{
  flake.meta.homepage.services.backup = {
    category = "Monitoring";
    name = "Backrest";
    description = "Restic Backup Browser";
    icon = "mdi-backup-restore";
    href = "https://${hosts.backup}";
    # 127.0.0.1, not localhost: Backrest only binds IPv4 loopback, and pasta
    # resets connections the container makes to ::1.
    siteMonitor = "http://127.0.0.1:${toString backrestPort}";
    # No credentials: Backrest's auth is disabled (see backrestConfig) and it
    # only listens on loopback behind the Caddy forward-auth.
    widget = {
      type = "backrest";
      url = "http://127.0.0.1:${toString backrestPort}";
    };
    pingPort = backrestPort;
  };

  # Backrest reads the repositories through the append-only gateway sockets
  # (services.backup-gateway.socketDir), not with the storage credentials. It
  # gets one repository, and the group that reaches its socket, for every backup
  # job, so a new job needs no entry here.
  flake.modules.nixos.homelab-backup =
    nixosArgs@{ pkgs, ... }:
    let
      jobs = jobsOf nixosArgs.config;

      backrestRepos = map (j: {
        id = j.name;
        uri = "rest:http+unix://${nixosArgs.config.services.backup-gateway.socketDir}/${j.name}.sock:/";
        env = [ "RESTIC_PASSWORD_FILE=${j.job.encryptionKey}" ];
        auto_initialize = true;
      }) jobs;

      backrestConfig = pkgs.writeText "backrest-config.json" (
        builtins.toJSON {
          modno = 1;
          version = 6;
          instance = nixosArgs.config.networking.hostName;
          repos = backrestRepos;
          auth = {
            disabled = true;
          };
        }
      );
    in
    {
      users.users.${backrestUser} = {
        uid = backrestUid;
        isSystemUser = true;
        group = backrestGroup;
        extraGroups = [ "homelab-users" ] ++ lib.unique (map (j: j.group) jobs);
        home = backrestDataDir;
        createHome = true;
        autoSubUidGidRange = true;
        linger = true;
      };

      users.groups.${backrestGroup} = {
        gid = backrestGid;
      };

      systemd.tmpfiles.rules = [
        "d ${backrestDataDir} 0750 ${backrestUser} ${backrestGroup} -"
        "d ${backrestConfigDir} 0750 ${backrestUser} ${backrestGroup} -"
        "d ${backrestCacheDir} 0750 ${backrestUser} ${backrestGroup} -"
      ];

      home-manager.users.${backrestUser} = {
        home.username = backrestUser;
        home.stateVersion = "26.05";
        imports = with config.flake.modules.homeManager; [
          base
          backup
        ];
      };

      systemd.services.backrest = {
        description = "Backrest - Restic Web UI";
        after = [
          "network.target"
          "systemd-tmpfiles-setup.service"
        ];
        requires = [ "systemd-tmpfiles-setup.service" ];
        wantedBy = [ "multi-user.target" ];

        environment = {
          BACKREST_CONFIG = "${backrestConfigDir}/config.json";
          BACKREST_DATA = backrestDataDir;
          BACKREST_RESTIC_COMMAND = "${pkgs.restic}/bin/restic";
          XDG_CACHE_HOME = backrestCacheDir;
          HOME = backrestDataDir;
        };

        serviceConfig = {
          Type = "simple";
          User = backrestUser;
          Group = backrestGroup;
          ExecStartPre = "${lib.getExe' pkgs.coreutils "test"} -x ${pkgs.backrest}/bin/backrest";
          ExecStart = "${pkgs.backrest}/bin/backrest -bind-address 127.0.0.1:${toString backrestPort}";
          Restart = "on-failure";
          RestartSec = "10";

          StandardOutput = "journal";
          StandardError = "journal";
          SyslogIdentifier = "backrest";

          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          ReadWritePaths = [
            backrestDataDir
            backrestConfigDir
            backrestCacheDir
          ];
          ReadOnlyPaths = [ "/run/secrets" ];
        };

        preStart = ''
          cp ${backrestConfig} ${backrestConfigDir}/config.json
          chown ${backrestUser}:${backrestGroup} ${backrestConfigDir}/config.json
          chmod 640 ${backrestConfigDir}/config.json
        '';
      };

      services.caddy.virtualHosts."${hosts.backup}" = {
        extraConfig = ''
          import auth_protected
          import reverse_proxy_common
          reverse_proxy localhost:${toString backrestPort}
        '';
      };
    };
}
