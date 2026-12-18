{
  config,
  ...
}:
let
  immichUid = 903;
  immichGid = 903;
  immichUser = "immich";
  immichGroup = "immich";
  immichAppDir = "/var/lib/podman/immich";
  immichDataDir = "/var/lib/data/immich";

  hosts = config.flake.meta.reverse-proxy.hosts;
  reverseProxyPort = config.flake.meta.reverse-proxy.ports.immich;
  immichPort = 2283;
  immichDbUser = "postgres";
  immichDbName = "immich";

  immichConfig = {
    storageTemplate = {
      enabled = true;
      hashVerificationEnabled = true;
      template = "{{y}}/{{y}}-{{MM}}-{{dd}}/{{filename}}";
    };
    oauth = {
      enabled = true;
      autoLaunch = false;
      autoRegister = true;
      buttonText = "Login with Authelia";
      clientId = config.flake.meta.oidc-clients.immich.clientId;
      clientSecret = "";
      defaultStorageQuota = 0;
      issuerUrl = "https://${hosts.auth}";
      mobileOverrideEnabled = false;
      mobileRedirectUri = "";
      profileSigningAlgorithm = "none";
      roleClaim = "immich_role";
      scope = "openid email profile";
      signingAlgorithm = "RS256";
      storageLabelClaim = "preferred_username";
      storageQuotaClaim = "immich_quota";
      timeout = 30000;
      tokenEndpointAuthMethod = "client_secret_post";
    };
    passwordLogin = {
      enabled = true;
    };
  };
in
{
  flake.meta.homepage.services.immich = {
    category = "Media";
    name = "Immich";
    description = "Photo & Video Management";
    icon = "sh-immich.webp";
    href = "https://${hosts.immich}";
    siteMonitor = "http://localhost:${toString reverseProxyPort}";
    # The key (secret homepage/immich_key) is an Immich API key with the
    # server.statistics permission: Account Settings > API Keys. Version 2 is
    # for Immich >= 1.118.
    widgets = [
      {
        type = "immich";
        url = "http://localhost:${toString reverseProxyPort}";
        key = "{{HOMEPAGE_FILE_IMMICH_KEY}}";
        version = 2;
      }
    ];
    container = "immich-server";
    dockerServer = "immich";
    dockerSocketProxyPort = config.flake.meta.reverse-proxy.ports.immich-docker-socket-proxy;
    pingPort = reverseProxyPort;
  };

  flake.meta.oidc-clients.immich = {
    clientId = "immich";
    clientName = "Immich";
    policy = "two_factor";
    redirectUris = [
      "https://${hosts.immich}/auth/login"
      "https://${hosts.immich}/user-settings"
      "app.immich:///oauth-callback"
    ];
    extraYamlLines = [
      ''token_endpoint_auth_method: "client_secret_post"''
      "require_pkce: false"
      ''id_token_signed_response_alg: "RS256"''
      ''userinfo_signed_response_alg: "RS256"''
    ];
  };

  flake.modules.nixos.homelab-immich = {
    users.users.${immichUser} = {
      uid = immichUid;
      isSystemUser = true;
      group = immichGroup;
      extraGroups = [
        "homelab-users"
      ];
      createHome = true;
      home = "/var/lib/${immichUser}";
      autoSubUidGidRange = true;
      linger = true;
    };

    users.groups.${immichGroup} = {
      gid = immichGid;
    };

    systemd.tmpfiles.rules = [
      "d ${immichAppDir} 0750 ${immichUser} ${immichGroup} -"
      "d ${immichDataDir} 0750 ${immichUser} ${immichGroup} -"
      "d ${immichDataDir}/postgresql 0750 ${immichUser} ${immichGroup} -"
      "d ${immichDataDir}/postgresql/data 0750 ${immichUser} ${immichGroup} -"
      "d ${immichDataDir}/postgresql/wal 0750 ${immichUser} ${immichGroup} -"
      "d ${immichDataDir}/redis 0750 ${immichUser} ${immichGroup} -"
    ];

    boot.initrd.impermanence.persist.directories = [
      {
        directory = immichAppDir;
        user = immichUser;
        group = immichGroup;
        mode = "0750";
      }
    ];

    home-manager.users.${immichUser} = {
      imports = with config.flake.modules.homeManager; [
        base
        backup
        podman-secrets
        homelab-docker-socket-proxy
        homelab-beszel-agent
        homelab-immich
      ];
      home.username = immichUser;
      home.stateVersion = "26.05";
      services.homelab-beszel-agent.port = config.flake.meta.reverse-proxy.ports.beszel-agent-immich;
      services.homelab-docker-socket-proxy.port =
        config.flake.meta.reverse-proxy.ports.immich-docker-socket-proxy;
    };

    sops.secrets = {
      "immich/db_password" = {
        owner = immichUser;
        group = immichGroup;
      };
      "immich/oidc_client_secret" = {
        owner = immichUser;
        group = immichGroup;
      };
      "immich/backup_encryption_key" = {
        owner = immichUser;
        group = immichGroup;
        mode = "0640";
      };
      "authelia_oidc/immich" = {
        owner = config.flake.meta.users.authelia.name;
        group = config.flake.meta.users.authelia.primaryGroup;
        restartUnits = [ "authelia-default.service" ];
      };
    };

    services.caddy.virtualHosts."${hosts.immich}" = {
      extraConfig = ''
        import reverse_proxy_common

        # No request_body_default: its 10MB cap would still apply on top of
        # this one and reject videos.
        request_body {
          max_size 50GB
        }

        reverse_proxy localhost:${toString reverseProxyPort} {
          transport http {
            read_timeout 600s
            write_timeout 600s
          }
        }
      '';
    };
  };

  flake.modules.homeManager.homelab-immich =
    {
      osConfig,
      pkgs,
      lib,
      ...
    }:
    let
      sharedEnv = {
        DB_HOSTNAME = "immich-db";
        DB_PORT = "5432";
        DB_DATABASE_NAME = immichDbName;
        DB_USERNAME = immichDbUser;
        DB_VECTOR_EXTENSION = "vectorchord";
        REDIS_HOSTNAME = "immich-redis";
        REDIS_PORT = "6379";
        TZ = osConfig.time.timeZone;
      };

      sharedSecrets = {
        DB_PASSWORD = osConfig.sops.secrets."immich/db_password".path;
      };

      immichBaseConfigFile = pkgs.writeText "immich-config-base.json" (builtins.toJSON immichConfig);

      immichRuntimeConfigPath = "${immichAppDir}/config/immich.json";

      immichGenerateConfig = lib.getExe (
        pkgs.writeShellApplication {
          name = "immich-generate-config";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.jq
          ];
          text = ''
            install -D -m 600 /dev/null "${immichRuntimeConfigPath}"
            ${lib.getExe pkgs.jq} \
              --arg clientSecret "$(<${osConfig.sops.secrets."immich/oidc_client_secret".path})" \
              '.oauth.clientSecret = $clientSecret' \
              "${immichBaseConfigFile}" > "${immichRuntimeConfigPath}"
          '';
        }
      );
    in
    {
      config = {
        systemd.user.tmpfiles.rules = [
          "d ${immichAppDir}/photos 0750 ${immichUser} ${immichGroup} -"
          "d ${immichAppDir}/ml-models 0750 ${immichUser} ${immichGroup} -"
          "d ${immichAppDir}/ml-dotcache 0750 ${immichUser} ${immichGroup} -"
          "d ${immichAppDir}/ml-config 0750 ${immichUser} ${immichGroup} -"
          "d ${immichAppDir}/config 0750 ${immichUser} ${immichGroup} -"
          "d ${immichAppDir}/cache 0750 ${immichUser} ${immichGroup} -"
        ]
        ++
          lib.concatMap
            (folder: [
              "d ${immichAppDir}/photos/${folder} 0750 ${immichUser} ${immichGroup} -"
              "f ${immichAppDir}/photos/${folder}/.immich 0640 ${immichUser} ${immichGroup} -"
            ])
            [
              "thumbs"
              "encoded-video"
              "backups"
            ];

        services.backup.jobs.immich = {
          paths = [
            "${immichAppDir}/photos/library"
            "${immichAppDir}/photos/upload"
            "${immichAppDir}/photos/profile"
          ];
          schedule = "daily";
          retention = "standard";
          providers = [
            "koofr"
            "proton-drive"
          ];
          encryptionKey = osConfig.sops.secrets."immich/backup_encryption_key".path;
          db = {
            type = "postgresql";
            user = "postgres";
            container = {
              type = "podman";
              name = "immich-db";
            };
          };
        };

        services.podman.enable = true;
        services.podman.networks.immich.driver = "bridge";

        services.podman.containers.immich-server = {
          image = "ghcr.io/immich-app/immich-server:v4.0.0@sha256:88829492f94adbfd74200408039fb0be870ebeff1c374976a55a8bfdc7f90ed0";
          autoStart = true;
          userNS = "keep-id:uid=1000,gid=1000";
          dropCapabilities = [ "ALL" ];
          network = [ "immich.network" ];
          networkAlias = [ "immich-server" ];
          ports = [ "${toString reverseProxyPort}:${toString immichPort}" ];

          volumes = [
            "${immichAppDir}/photos:/data"
            "${immichAppDir}/cache:/cache"
            "/etc/localtime:/etc/localtime:ro"
            "${immichRuntimeConfigPath}:/config/immich.json:ro"
          ];

          environment = sharedEnv // {
            IMMICH_CONFIG_FILE = "/config/immich.json";
            IMMICH_ALLOW_SETUP = "false";
            IMMICH_TRUSTED_PROXIES = "10.89.0.0/16";
          };

          secrets = sharedSecrets;

          extraConfig = {
            Unit = {
              After = [ "systemd-tmpfiles-setup.service" ];
              Wants = [ "systemd-tmpfiles-setup.service" ];
            };
            Container = {
              LogDriver = "journald";
              SecurityLabelDisable = false;
              Memory = "2g";
              NoNewPrivileges = true;
              # HealthCmd = "wget --no-verbose --tries=1 --spider http://localhost:2283/api/server/ping || exit 1";
              # HealthInterval = "30s";
              # HealthTimeout = "10s";
              # HealthRetries = 3;
            };
            Service = {
              ExecStartPre = [ "${immichGenerateConfig}" ];
            };
          };
        };

        services.podman.containers.immich-machine-learning = {
          image = "ghcr.io/immich-app/immich-machine-learning:v4.0.0@sha256:bf48002b2d1a0e0a63fd4c9d9f43e554fc92c3f488bcf11952f3efe33fb5ca87";
          autoStart = true;
          userNS = "keep-id:uid=1000,gid=1000";
          dropCapabilities = [ "ALL" ];
          network = [ "immich.network" ];
          networkAlias = [ "immich-machine-learning" ];

          volumes = [
            "${immichAppDir}/ml-models:/cache"
            "${immichAppDir}/ml-dotcache:/.cache"
            "${immichAppDir}/ml-config:/.config"
          ];

          environment = sharedEnv;

          secrets = {
            DB_PASSWORD = osConfig.sops.secrets."immich/db_password".path;
          };

          extraConfig = {
            Unit = {
              After = [ "systemd-tmpfiles-setup.service" ];
              Wants = [ "systemd-tmpfiles-setup.service" ];
            };
            Container = {
              Memory = "3g";
              NoNewPrivileges = true;
              # HealthCmd = "wget --no-verbose --tries=1 --spider http://localhost:3003/ping || exit 1";
              # HealthInterval = "30s";
              # HealthTimeout = "10s";
              # HealthRetries = 3;
            };
          };
        };

        services.podman.containers.immich-redis = {
          image = "docker.io/valkey/valkey:9@sha256:1789cb9924bde095461d6d1f4543deefa5929aaff7808a86f4b8f0f275a60b91";
          autoStart = true;
          userNS = "keep-id:uid=999,gid=999";
          dropCapabilities = [ "ALL" ];
          network = [ "immich.network" ];
          networkAlias = [ "immich-redis" ];
          volumes = [ "${immichDataDir}/redis:/data" ];

          extraConfig = {
            Unit = {
              After = [ "systemd-tmpfiles-setup.service" ];
              Wants = [ "systemd-tmpfiles-setup.service" ];
            };
            Container = {
              LogDriver = "journald";
              HealthCmd = "redis-cli ping || exit 1";
              HealthInterval = "5s";
              HealthTimeout = "5s";
              HealthRetries = 5;
              Memory = "128m";
              NoNewPrivileges = true;
            };
          };
        };

        services.podman.containers.immich-db = {
          # The -upgrade image migrates the data directory to PG 19 on first
          # start. Once done, switch to the plain 19-vectorchord1.5.0 image.
          image = "ghcr.io/immich-app/postgres:19-vectorchord1.5.0-upgrade@sha256:7b4d976b9e08176b2f7263e3b22f1d0cb9407d71686bf1c58a79a1728156e26d";
          autoStart = true;
          userNS = "keep-id:uid=999,gid=999";
          dropCapabilities = [ "ALL" ];
          network = [ "immich.network" ];
          networkAlias = [ "immich-db" ];
          volumes = [
            "${immichDataDir}/postgresql/data:/var/lib/postgresql/data"
            "${immichDataDir}/postgresql/wal:/var/lib/postgresql/waldir"
          ];

          environment = {
            POSTGRES_USER = immichDbUser;
            POSTGRES_DB = immichDbName;
            POSTGRES_INITDB_ARGS = "--waldir=/var/lib/postgresql/waldir --data-checksums";
          };

          secrets = {
            POSTGRES_PASSWORD = osConfig.sops.secrets."immich/db_password".path;
          };

          extraConfig = {
            Unit = {
              After = [ "systemd-tmpfiles-setup.service" ];
              Wants = [ "systemd-tmpfiles-setup.service" ];
            };
            Container = {
              LogDriver = "journald";
              ShmSize = "128m";
              Memory = "2g";
              NoNewPrivileges = true;
              HealthCmd = "pg_isready -U ${immichDbUser} -d ${immichDbName} || exit 1";
              HealthInterval = "5s";
              HealthTimeout = "5s";
              HealthRetries = 5;
            };
          };
        };
      };
    };
}
