{ config, ... }:
let
  reactiveResumeUid = 907;
  reactiveResumeGid = 907;
  reactiveResumeUser = "reactive-resume";
  reactiveResumeGroup = "reactive-resume";
  reactiveResumeAppDir = "/var/lib/podman/reactive-resume";
  reactiveResumeDataDir = "/var/lib/data/reactive-resume";

  hosts = config.flake.meta.reverse-proxy.hosts;
  reverseProxyPort = config.flake.meta.reverse-proxy.ports.reactive-resume;

  reactiveResumeImage = "amruthpillai/reactive-resume:v5.2.4@sha256:f14f499187037ee613d0b6e489f259b3328e82e314256889e1e3d18a65d48723";
  reactiveResumePort = 3000;
  reactiveResumeDbName = "rxresume";
  reactiveResumeDbUser = "rxresume";
  reactiveResumeAppUrl = "https://${hosts.rxresume}";
  reactiveResumeOidcClientId = config.flake.meta.oidc-clients.reactive-resume.clientId;
in
{
  flake.meta.homepage.services.reactive-resume = {
    category = "Productivity";
    name = "Reactive Resume";
    description = "Resume Builder";
    icon = "sh-reactive-resume.webp";
    href = "https://${hosts.rxresume}";
    siteMonitor = "http://localhost:${toString reverseProxyPort}/api/health";
    container = "reactive-resume";
    dockerServer = "reactive-resume";
    dockerSocketProxyPort = config.flake.meta.reverse-proxy.ports.reactive-resume-docker-socket-proxy;
    showStats = false;
    pingPort = reverseProxyPort;
    widget = config.flake.lib.beszel.mkWidget {
      systemId = "Reactive Resume";
    };
  };

  flake.meta.oidc-clients.reactive-resume = {
    clientId = "reactive-resume";
    clientName = "Reactive Resume";
    policy = "two_factor";
    redirectUris = [ "https://${hosts.rxresume}/api/auth/oauth2/callback/custom" ];
  };

  flake.modules.nixos.homelab-reactive-resume = {
    users.users.${reactiveResumeUser} = {
      uid = reactiveResumeUid;
      isSystemUser = true;
      group = reactiveResumeGroup;
      extraGroups = [
        "homelab-users"
      ];
      createHome = true;
      home = "/var/lib/${reactiveResumeUser}";
      autoSubUidGidRange = true;
      linger = true;
    };

    users.groups.${reactiveResumeGroup} = {
      gid = reactiveResumeGid;
    };

    home-manager.users.${reactiveResumeUser} = {
      imports = with config.flake.modules.homeManager; [
        base
        backup
        podman-secrets
        homelab-beszel-agent
        homelab-docker-socket-proxy
        homelab-reactive-resume
      ];
      home.username = reactiveResumeUser;
      home.stateVersion = "26.05";
      services.homelab-docker-socket-proxy.port =
        config.flake.meta.reverse-proxy.ports.reactive-resume-docker-socket-proxy;
      services.homelab-beszel-agent.port =
        config.flake.meta.reverse-proxy.ports.beszel-agent-reactive-resume;
    };

    sops.secrets = {
      "reactive-resume/auth_secret" = {
        owner = reactiveResumeUser;
        group = reactiveResumeGroup;
      };
      "reactive-resume/backup_encryption_key" = {
        owner = reactiveResumeUser;
        group = reactiveResumeGroup;
        mode = "0640";
      };

      "reactive-resume/db_password" = {
        owner = reactiveResumeUser;
        group = reactiveResumeGroup;
      };
      "reactive-resume/encryption_secret" = {
        owner = reactiveResumeUser;
        group = reactiveResumeGroup;
      };
      "reactive-resume/oidc_client_secret" = {
        owner = reactiveResumeUser;
        group = reactiveResumeGroup;
      };
      "authelia_oidc/reactive-resume" = {
        owner = config.flake.meta.users.authelia.name;
        group = config.flake.meta.users.authelia.primaryGroup;
        restartUnits = [ "authelia-default.service" ];
      };
    };

    systemd.tmpfiles.rules = [
      "d ${reactiveResumeAppDir} 0750 ${reactiveResumeUser} ${reactiveResumeGroup} -"
      "d ${reactiveResumeDataDir} 0750 ${reactiveResumeUser} ${reactiveResumeGroup} -"
      "d ${reactiveResumeDataDir}/postgresql 0750 ${reactiveResumeUser} ${reactiveResumeGroup} -"
      "d ${reactiveResumeDataDir}/postgresql/data 0750 ${reactiveResumeUser} ${reactiveResumeGroup} -"
      "d ${reactiveResumeDataDir}/postgresql/wal 0750 ${reactiveResumeUser} ${reactiveResumeGroup} -"
    ];

    boot.initrd.impermanence.persist.directories = [
      {
        directory = reactiveResumeAppDir;
        user = reactiveResumeUser;
        group = reactiveResumeGroup;
        mode = "0750";
      }
    ];

    services.caddy.virtualHosts."${hosts.rxresume}" = {
      extraConfig = ''
        import auth_protected
        import reverse_proxy_common
        import request_body_default
        reverse_proxy localhost:${toString reverseProxyPort}
      '';
    };
  };

  flake.modules.homeManager.homelab-reactive-resume =
    { osConfig, pkgs, ... }:
    let
      entrypointScript = pkgs.writeTextFile {
        name = "reactive-resume-entrypoint";
        executable = true;
        text = ''
          #!/bin/sh
          export DATABASE_URL="postgresql://${reactiveResumeDbUser}:''${DATABASE_PASSWORD}@db:5432/${reactiveResumeDbName}"
          exec "$@"
        '';
      };
      oidcEnv = {
        OAUTH_CLIENT_ID = reactiveResumeOidcClientId;
        OAUTH_PROVIDER_NAME = "Authelia";
        OAUTH_DISCOVERY_URL = "https://${hosts.auth}/.well-known/openid-configuration";
        OAUTH_SCOPES = "openid profile email";
      };

      oidcSecrets = {
        OAUTH_CLIENT_SECRET = osConfig.sops.secrets."reactive-resume/oidc_client_secret".path;
      };
    in
    {
      config = {
        systemd.user.tmpfiles.rules = [
          "d ${reactiveResumeAppDir}/data 0750 ${reactiveResumeUser} ${reactiveResumeGroup} -"
        ];

        services.backup.jobs.reactive-resume = {
          # Uploaded pictures (no S3 is configured, so they are stored here).
          paths = [ "${reactiveResumeAppDir}/data" ];
          schedule = "daily";
          retention = "standard";
          providers = [ "koofr" ];
          encryptionKey = osConfig.sops.secrets."reactive-resume/backup_encryption_key".path;
          db = {
            type = "postgresql";
            user = "rxresume";
            container = {
              type = "podman";
              name = "reactive-resume-db";
            };
          };
        };

        services.podman.enable = true;
        services.podman.networks.reactive-resume.driver = "bridge";

        services.podman.containers.reactive-resume-db = {
          image = "docker.io/library/postgres:16.15@sha256:f9a7b9ebf6f56201f949db745e47bc423c0f0f8294bafe991cc10bf74b029657";
          autoStart = true;
          userNS = "keep-id:uid=999,gid=999";
          dropCapabilities = [ "ALL" ];
          network = [ "reactive-resume.network" ];
          networkAlias = [ "db" ];
          volumes = [
            "${reactiveResumeDataDir}/postgresql/data:/var/lib/postgresql/data"
            "${reactiveResumeDataDir}/postgresql/wal:/var/lib/postgresql/waldir"
          ];

          environment = {
            TZ = osConfig.time.timeZone;
            POSTGRES_USER = reactiveResumeDbUser;
            POSTGRES_DB = reactiveResumeDbName;
            POSTGRES_INITDB_ARGS = "--waldir=/var/lib/postgresql/waldir --data-checksums";
          };

          secrets = {
            POSTGRES_PASSWORD = osConfig.sops.secrets."reactive-resume/db_password".path;
          };

          extraConfig = {
            Unit = {
              After = [ "systemd-tmpfiles-setup.service" ];
              Wants = [ "systemd-tmpfiles-setup.service" ];
            };
            Container = {
              LogDriver = "journald";
              HealthCmd = "pg_isready -U ${reactiveResumeDbUser} -d ${reactiveResumeDbName}";
              HealthInterval = "5s";
              HealthTimeout = "5s";
              HealthRetries = 5;
              Memory = "512m";
              NoNewPrivileges = true;
            };
          };
        };

        services.podman.containers.reactive-resume = {
          image = reactiveResumeImage;
          autoStart = true;
          userNS = "keep-id:uid=1000,gid=1000";
          dropCapabilities = [ "ALL" ];
          network = [ "reactive-resume.network" ];
          networkAlias = [ "app" ];
          ports = [ "${toString reverseProxyPort}:${toString reactiveResumePort}" ];

          volumes = [
            "${entrypointScript}:/entrypoint.sh:ro"
            "${reactiveResumeAppDir}/data:/app/data"
          ];

          environment = {
            TZ = osConfig.time.timeZone;
            APP_URL = reactiveResumeAppUrl;
            AUTH_TRUST_HOST = "true";
            BETTER_AUTH_URL = reactiveResumeAppUrl;
            FLAG_DISABLE_EMAIL_AUTH = "true";
            FLAG_DISABLE_IMAGE_PROCESSING = "false";
          }
          // oidcEnv;

          secrets = {
            AUTH_SECRET = osConfig.sops.secrets."reactive-resume/auth_secret".path;
            ENCRYPTION_SECRET = osConfig.sops.secrets."reactive-resume/encryption_secret".path;
            DATABASE_PASSWORD = osConfig.sops.secrets."reactive-resume/db_password".path;
          }
          // oidcSecrets;

          extraConfig = {
            Unit = {
              After = [
                "systemd-tmpfiles-setup.service"
                "podman-reactive-resume-db.service"
              ];
              Wants = [ "systemd-tmpfiles-setup.service" ];
              Requires = [ "podman-reactive-resume-db.service" ];
            };
            Container = {
              LogDriver = "journald";
              Entrypoint = [ "/entrypoint.sh" ];
              Exec = "node apps/server/dist/index.mjs";
              HealthCmd = "node -e \"fetch('http://127.0.0.1:3000/api/health').then((r) => { if (!r.ok) process.exit(1); }).catch(() => process.exit(1));\"";
              HealthInterval = "30s";
              HealthTimeout = "10s";
              HealthRetries = 3;
              HealthStartPeriod = "30s";
              Memory = "1g";
              NoNewPrivileges = true;
            };
          };
        };
      };
    };
}
