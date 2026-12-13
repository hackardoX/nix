{ config, lib, ... }:
let
  inherit (config.flake.lib.backup) jobsOf targetsOf;

  backrestUid = 920;
  backrestGid = 920;
  backrestUser = "backrest";
  backrestGroup = "backrest";
  backrestAppDir = "/var/lib/backrest";
  backrestDataDir = "/var/lib/data/backrest";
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
  # gets one repository for every backup job and provider, and the group that
  # reaches its sockets, so a new job needs no entry here.
  flake.modules.nixos.homelab-backup =
    nixosArgs@{ pkgs, ... }:
    let
      jobs = jobsOf nixosArgs.config;

      backrestRepos = map (j: {
        inherit (j) id;
        uri = "rest:http+unix://${nixosArgs.config.services.backup-gateway.socketDir}/${j.id}.sock:/";
        env = [ "RESTIC_PASSWORD_FILE=${j.job.encryptionKey}" ];
        auto_initialize = true;
      }) (targetsOf nixosArgs.config);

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
        home = backrestAppDir;
        createHome = true;
        autoSubUidGidRange = true;
        linger = true;
      };

      users.groups.${backrestGroup} = {
        gid = backrestGid;
      };

      systemd.tmpfiles.rules = [
        "d ${backrestAppDir} 0750 ${backrestUser} ${backrestGroup} -"
        "d ${backrestDataDir} 0750 ${backrestUser} ${backrestGroup} -"
        "d ${backrestConfigDir} 0750 ${backrestUser} ${backrestGroup} -"
        "d ${backrestCacheDir} 0750 ${backrestUser} ${backrestGroup} -"
      ];

      boot.initrd.impermanence.persist.directories = [
        {
          directory = backrestConfigDir;
          user = backrestUser;
          group = backrestGroup;
          mode = "0750";
        }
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
          HOME = backrestAppDir;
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
            backrestAppDir
            backrestDataDir
            backrestConfigDir
            backrestCacheDir
          ];
          ReadOnlyPaths = [ "/run/secrets" ];
        };

        preStart = ''
          config=${backrestConfigDir}/config.json
          if [ -s "$config" ] && ${lib.getExe pkgs.jq} --slurpfile old "$config" '
            ($old[0].repos // []) as $known
            | .repos |= map(
                . as $repo
                | ([$known[] | select(.id == $repo.id and .uri == $repo.uri and (.guid // "") != "")] | first) as $k
                | if $k then del($repo.auto_initialize) + { guid: $k.guid } else $repo end
              )
          ' ${backrestConfig} > "$config.new"; then
            mv "$config.new" "$config"
          else
            rm -f "$config.new"
            cp ${backrestConfig} "$config"
          fi
          chown ${backrestUser}:${backrestGroup} "$config"
          chmod 640 "$config"
        '';
      };

      services.caddy.virtualHosts."${hosts.backup}" = {
        extraConfig = ''
          import auth_protected
          import reverse_proxy_common
          import request_body_default
          reverse_proxy localhost:${toString backrestPort}
        '';
      };
    };
}
