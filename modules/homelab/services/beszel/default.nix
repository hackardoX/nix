{
  config,
  lib,
  ...
}:
let
  beszelUid = 908;
  beszelGid = 908;
  beszelUser = "beszel";
  beszelGroup = "beszel";
  beszelDataDir = "/var/lib/data/beszel";

  hosts = config.flake.meta.reverse-proxy.hosts;
  beszelHubPort = config.flake.meta.reverse-proxy.ports.beszel;

  agentPorts = lib.mapAttrsToList (_: v: v) (
    lib.filterAttrs (n: _: lib.hasPrefix "beszel-agent-" n) config.flake.meta.reverse-proxy.ports
  );
in
{
  flake.meta.homepage.services.beszel = {
    category = "Beszel";
    name = "Beszel";
    description = "Server Monitoring";
    icon = "sh-beszel.webp";
    href = "https://${hosts.monitoring}";
    siteMonitor = "http://localhost:${toString beszelHubPort}";
    pingPort = beszelHubPort;
    # Both go in `widgets`: Homepage appends a singular `widget` after `widgets` when it renders,
    # but its widget API then looks the index up in the raw `widgets` list, which has no entry for
    # it (403 "Unknown proxy service type").
    widgets = [
      # The browser loads the iframe, not Homepage, so src is the public URL.
      # The Caddy vhost below must allow Homepage to frame it.
      {
        type = "iframe";
        name = "Beszel";
        src = "https://${hosts.monitoring}";
        classes = "h-screen w-full";
      }
      (config.flake.lib.beszel.mkWidget {
        systemId = "HomeLab";
      })
    ];
  };

  flake.meta.oidc-clients.beszel = {
    clientId = "beszel";
    clientName = "Monitoring";
    policy = "admin-only";
    redirectUris = [ "https://${hosts.monitoring}/api/oauth2-redirect" ];
  };

  flake.modules.nixos.homelab-beszel = nixosArgs: {
    users.users.${beszelUser} = {
      uid = beszelUid;
      isSystemUser = true;
      group = beszelGroup;
      extraGroups = [
        "homelab-users"
      ];
      createHome = true;
      home = "/var/lib/${beszelUser}";
      autoSubUidGidRange = true;
      linger = true;
    };

    users.groups.${beszelGroup} = {
      gid = beszelGid;
    };

    systemd.tmpfiles.rules = [
      "d ${beszelDataDir} 0750 ${beszelUser} ${beszelGroup} -"
    ];

    services.caddy.virtualHosts."${hosts.monitoring}" = {
      # Homepage embeds the hub in an iframe. reverse_proxy_common sets
      # X-Frame-Options SAMEORIGIN and frame-ancestors 'self', which block
      # that, so this lets the Homepage origin frame it. Keep it above the
      # imports: Caddy applies deferred header changes from the last handler
      # to the first, so the one listed first wins.
      extraConfig = ''
        header {
          -X-Frame-Options
          Content-Security-Policy "frame-ancestors 'self' https://${hosts.homepage}; base-uri 'self'; object-src 'none'"
        }
        import auth_protected
        import reverse_proxy_common
        import request_body_default
        reverse_proxy localhost:${toString beszelHubPort}
      '';
    };

    sops.secrets = {
      "beszel/email" = {
        owner = beszelUser;
        group = beszelGroup;
      };
      "beszel/password" = {
        owner = beszelUser;
        group = beszelGroup;
      };
      "beszel/ssh_private_key" = {
        owner = beszelUser;
        group = beszelGroup;
      };
      "beszel/ssh_public_key" = {
        owner = beszelUser;
        group = beszelGroup;
        mode = "0644";
      };
      "beszel/backup_encryption_key" = {
        owner = beszelUser;
        group = beszelGroup;
        mode = "0640";
      };
      "authelia_oidc/beszel" = {
        owner = config.flake.meta.users.authelia.name;
        group = config.flake.meta.users.authelia.primaryGroup;
        restartUnits = [ "authelia-default.service" ];
      };
    };

    home-manager.users.${beszelUser} = {
      imports = with config.flake.modules.homeManager; [
        base
        backup
        podman-secrets
        homelab-beszel
      ];
      home.username = beszelUser;
      home.stateVersion = "26.05";
    };

    services.beszel.agent = {
      enable = true;
      smartmon.enable = true;
      # If SMART data doesn't appear, uncomment and list your devices:
      # smartmon.deviceAllow = [ "/dev/sda" "/dev/sdb" "/dev/nvme0" ];
      environment = {
        KEY_FILE = nixosArgs.config.sops.secrets."beszel/ssh_public_key".path;
        LISTEN = "127.0.0.1:${toString config.flake.meta.reverse-proxy.ports.beszel-agent-homelab}";
      };
    };
  };

  flake.modules.homeManager.homelab-beszel =
    { osConfig, ... }:
    let
      beszelPastaArgs = lib.concatStringsSep "," (
        [ "-t,${toString beszelHubPort}:8090" ]
        ++ (map (port: "-T,${toString port}:${toString port}") agentPorts)
      );
    in
    {

      # PocketBase runs its database in WAL mode, so a file copy of the live
      # data.db could be torn: the dump is a consistent copy.
      services.backup.jobs.beszel = {
        db = {
          type = "sqlite";
          dbPath = "${beszelDataDir}/data.db";
        };
        schedule = "weekly";
        retention = "extended";
        providers = [
          "koofr"
          "proton-drive"
        ];
        encryptionKey = osConfig.sops.secrets."beszel/backup_encryption_key".path;
      };

      services.podman.enable = true;

      services.podman.containers.beszel-hub = {
        image = "ghcr.io/henrygd/beszel/beszel:0.21.2@sha256:b0be90bd4aee2993fde763032a5098ce4386fba43cfe5031ec017b8d9e8c97a2";
        autoStart = true;
        userNS = "keep-id:uid=0,gid=0";
        network = [ "pasta:${beszelPastaArgs}" ];

        environment = {
          TZ = osConfig.time.timeZone;
          APP_URL = "https://${hosts.monitoring}";
          # Password auth must stay enabled until the admin manually configures Authelia OIDC
          # in the PocketBase Admin UI. After setup, it can optionally be disabled.
          DISABLE_PASSWORD_AUTH = "true";
          USER_CREATION = "true";
        };

        secrets = {
          USER_EMAIL = osConfig.sops.secrets."beszel/email".path;
          USER_PASSWORD = osConfig.sops.secrets."beszel/password".path;
        };

        volumes = [
          "${beszelDataDir}:/beszel_data"
          "${osConfig.sops.secrets."beszel/ssh_private_key".path}:/beszel_data/id_ed25519:ro"
          "${osConfig.sops.secrets."beszel/ssh_public_key".path}:/beszel_data/id_ed25519.pub:ro"
        ];

        extraConfig = {
          Container = {
            LogDriver = "journald";
            Memory = "256m";
            NoNewPrivileges = true;
          };
        };
      };
    };

  # Reusable home-manager module: each service user can import this to run a beszel agent
  # container that reports host + that user's containers to the Hub.
  flake.modules.homeManager.homelab-beszel-agent =
    hmArgs@{ osConfig, ... }:
    let
      cfg = hmArgs.config.services.homelab-beszel-agent;
    in
    {
      imports = [ config.flake.modules.homeManager.homelab-podman-socket ];

      options.services.homelab-beszel-agent = {
        port = lib.mkOption {
          type = lib.types.port;
          description = "TCP port for the agent SSH listener (on 127.0.0.1). Must be unique per host.";
        };
      };

      config = {
        services.podman.enable = true;

        services.podman.containers.homelab-beszel-agent = {
          image = "ghcr.io/henrygd/beszel/beszel-agent:0.21.2@sha256:343254226ae57a5cc6f8c23c755b1464730aba2abc7043116a2e222711ec6e1a";
          autoStart = true;
          userNS = "keep-id";
          dropCapabilities = [ "ALL" ];
          ports = [ "127.0.0.1:${toString cfg.port}:45876" ];

          environment = {
            TZ = osConfig.time.timeZone;
            LISTEN = "0.0.0.0:45876";
            DOCKER_HOST = "unix:///run/podman/podman.sock";
            KEY_FILE = "/run/beszel/agent-key.pub";
          };

          volumes = [
            "%t/podman/podman.sock:/run/podman/podman.sock:ro"
            "${osConfig.sops.secrets."beszel/ssh_public_key".path}:/run/beszel/agent-key.pub:ro"
          ];

          extraConfig.Container = {
            LogDriver = "journald";
            SecurityLabelDisable = true;
            Memory = "64m";
            NoNewPrivileges = true;
          };
        };
      };
    };
}
