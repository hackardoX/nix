{ config, ... }:
let
  inherit (config.flake.lib.backup) retentionPresets targetsOf;
  koofrEmail = config.flake.meta.users.hackardo.email;
in
{
  # Keeps the storage credentials away from the services that make backups.
  #
  # Without it every service user holds the storage account passwords, so one
  # compromised service can delete or overwrite every repository. With it, only
  # short-lived system units hold the passwords:
  #
  #   - backup-gateway-<job>-<provider>: one per backup job and provider, socket
  #     activated. It serves `backup/<job>` of that provider to restic over a unix
  #     socket in append-only mode (new files only; existing files cannot be
  #     overwritten, and only locks can be deleted). The socket belongs to the job
  #     user's group, so a service can reach its own repositories and no other.
  #   - backup-prune-<job>-<provider>: a weekly timer that applies the retention
  #     policy, which the append-only socket refuses.
  #
  # This stops a compromised service. It does not stop root on this host, who
  # can read the password and the repository keys.
  flake.modules.nixos.backup-gateway =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.services.backup-gateway;

      # Every restic job of every home-manager user, once per provider.
      targets = targetsOf config;

      # The providers a job can name. `credentials` are loaded into the unit's
      # credentials directory, and `env` defines the rclone remote `store` from
      # them. The Proton Drive password and OTP secret are stored obscured, the
      # way rclone wants them.
      providers = {
        koofr = {
          credentials.koofr-password = config.sops.secrets."rclone/koofr/password".path;
          # Koofr answers bursts of requests with 429 and rclone does not retry
          # it, so every gateway and prune process paces itself.
          env = ''
            export RCLONE_TPSLIMIT=10
            export RCLONE_TPSLIMIT_BURST=1
            export RCLONE_CONFIG_STORE_TYPE=koofr
            export RCLONE_CONFIG_STORE_ENDPOINT=https://app.koofr.net
            export RCLONE_CONFIG_STORE_USER=${lib.escapeShellArg koofrEmail}
            RCLONE_CONFIG_STORE_PASSWORD="$(tr -d '\n' < "$CREDENTIALS_DIRECTORY/koofr-password" | rclone obscure -)"
            export RCLONE_CONFIG_STORE_PASSWORD
          '';
        };
        proton-drive = {
          credentials = {
            proton-username = config.sops.secrets."rclone/proton-drive/username".path;
            proton-password = config.sops.secrets."rclone/proton-drive/password".path;
            proton-otp-secret-key = config.sops.secrets."rclone/proton-drive/otp-secret-key".path;
          };
          env = ''
            export RCLONE_CONFIG_STORE_TYPE=protondrive
            RCLONE_CONFIG_STORE_USERNAME="$(tr -d '\n' < "$CREDENTIALS_DIRECTORY/proton-username")"
            RCLONE_CONFIG_STORE_PASSWORD="$(tr -d '\n' < "$CREDENTIALS_DIRECTORY/proton-password")"
            RCLONE_CONFIG_STORE_OTP_SECRET_KEY="$(tr -d '\n' < "$CREDENTIALS_DIRECTORY/proton-otp-secret-key")"
            export RCLONE_CONFIG_STORE_USERNAME RCLONE_CONFIG_STORE_PASSWORD RCLONE_CONFIG_STORE_OTP_SECRET_KEY
          '';
        };
      };

      credentialsOf =
        j: lib.mapAttrsToList (name: path: "${name}:${path}") providers.${j.provider}.credentials;

      remote = j: "store:backup/${if j.job.destination != null then j.job.destination else j.name}";

      # rclone takes the remote definition from the environment, so no config
      # file with the passwords is ever written. They are read from the unit's
      # credentials directory.
      rcloneEnv = j: ''
        export RCLONE_CONFIG=/dev/null
        ${providers.${j.provider}.env}
      '';

      sandbox = {
        DynamicUser = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        RestrictNamespaces = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" ];
        UMask = "0077";
      };
    in
    {
      options.services.backup-gateway.providers = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        readOnly = true;
        default = lib.attrNames providers;
        description = ''
          Providers the gateway can serve. A backup job may only name these in
          `providers` while the gateway is enabled.
        '';
      };

      options.services.backup-gateway.socketDir = lib.mkOption {
        type = lib.types.path;
        default = "/run/backup-gateway";
        description = ''
          Directory holding one append-only restic socket per backup job
          (`<job>-<provider>.sock`). Home-manager backup jobs use it automatically.
        '';
      };

      config = lib.mkIf (targets != [ ]) {
        systemd.sockets = lib.listToAttrs (
          map (
            j:
            lib.nameValuePair "backup-gateway-${j.id}" {
              description = "Append-only restic socket for ${j.id}";
              wantedBy = [ "sockets.target" ];
              socketConfig = {
                ListenStream = "${cfg.socketDir}/${j.id}.sock";
                SocketUser = "root";
                SocketGroup = j.group;
                SocketMode = "0660";
              };
            }
          ) targets
        );

        systemd.services =
          lib.listToAttrs (
            map (
              j:
              lib.nameValuePair "backup-gateway-${j.id}" {
                description = "Append-only restic gateway for ${j.id}";
                wants = [ "network-online.target" ];
                after = [ "network-online.target" ];
                path = [
                  pkgs.coreutils
                  pkgs.rclone
                ];
                script = ''
                  ${rcloneEnv j}
                  exec rclone serve restic --append-only ${lib.escapeShellArg (remote j)}
                '';
                serviceConfig = sandbox // {
                  LoadCredential = credentialsOf j;
                };
              }
            ) targets
          )
          // lib.listToAttrs (
            map (
              j:
              lib.nameValuePair "backup-prune-${j.id}" {
                description = "Apply the retention policy to the ${j.id} backups";
                wants = [ "network-online.target" ];
                after = [ "network-online.target" ];
                path = [
                  pkgs.coreutils
                  pkgs.rclone
                  pkgs.restic
                ];
                environment = {
                  RESTIC_REPOSITORY = "rclone:${remote j}";
                  RESTIC_CACHE_DIR = "%C/backup-prune-${j.id}";
                };
                script = ''
                  ${rcloneEnv j}
                  export RESTIC_PASSWORD_FILE="$CREDENTIALS_DIRECTORY/repository-key"
                  # Stale locks of backups that were killed would block the prune.
                  restic unlock
                  restic forget --prune ${lib.concatStringsSep " " retentionPresets.${j.job.retention}}
                '';
                serviceConfig = sandbox // {
                  Type = "oneshot";
                  CacheDirectory = "backup-prune-${j.id}";
                  LoadCredential = credentialsOf j ++ [ "repository-key:${j.job.encryptionKey}" ];
                };
              }
            ) targets
          );

        systemd.timers = lib.listToAttrs (
          map (
            j:
            lib.nameValuePair "backup-prune-${j.id}" {
              description = "Weekly retention for the ${j.id} backups";
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnCalendar = "Sun 05:00";
                RandomizedDelaySec = "1h";
                Persistent = true;
              };
            }
          ) targets
        );
      };
    };
}
