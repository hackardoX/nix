{
  config,
  ...
}:
let
  jobOpsUid = 902;
  jobOpsGid = 902;
  jobOpsUser = "job-ops";
  jobOpsGroup = "job-ops";
  jobOpsAppDir = "/var/lib/podman/job-ops";
  jobOpsDataDir = "/var/lib/data/job-ops";

  hosts = config.flake.meta.reverse-proxy.hosts;
  reverseProxyPort = config.flake.meta.reverse-proxy.ports.job-ops;

  jobOpsImage = "ghcr.io/dakheera47/job-ops:v0.11.0@sha256:37b11b43f2e88b034a3b64066cedd530687e7f280d5a980b60af1714434ef43d";
  jobOpsPort = 3001;
  jobOpsModel = "lumo-max";
  jobOpsLlmProvider = "openai_compatible";
  jobOpsLlmBaseUrl = config.flake.meta.aiProviders.lumo.endpoint;

  jobOpsPublicBaseUrl = "https://${hosts.jobs}";
  jobOpsBasicAuthUser = "admin";

  # Reactive Resume is fetched over host loopback, not the public URL. The
  # public one is behind Caddy's auth_protected forward-auth, so an API-key
  # request (no Authelia session cookie) gets the login page instead of JSON.
  # pasta's -T mapping (set in the container below) forwards the container's
  # loopback to the host's, where Reactive Resume publishes its port.
  jobOpsRxresumePort = config.flake.meta.reverse-proxy.ports.reactive-resume;
  jobOpsRxresumeUrl = "http://127.0.0.1:${toString jobOpsRxresumePort}";
  jobOpsGmailOauthClientId = "776086063215-ue41fr70dcfbqs70pg5p26r9emndv7m1.apps.googleusercontent.com";
  jobOpsAdzunaAppId = "47ca24d5";

in
{
  flake.meta.homepage.services.job-ops = {
    category = "Productivity";
    name = "Job-Ops";
    description = "AI Job Application Assistant";
    icon = "mdi-briefcase-outline";
    href = "https://${hosts.jobs}";
    siteMonitor = "http://localhost:${toString reverseProxyPort}";
    container = "job-ops";
    dockerServer = "job-ops";
    dockerSocketProxyPort = config.flake.meta.reverse-proxy.ports.job-ops-docker-socket-proxy;
    pingPort = reverseProxyPort;
    widget = config.flake.lib.beszel.mkWidget {
      systemId = "Job Ops";
    };
  };

  flake.modules.nixos.homelab-job-ops = {
    users.users.${jobOpsUser} = {
      uid = jobOpsUid;
      isSystemUser = true;
      group = jobOpsGroup;
      extraGroups = [
        "homelab-users"
      ];
      createHome = true;
      home = "/var/lib/${jobOpsUser}";
      autoSubUidGidRange = true;
      linger = true;
    };

    users.groups.${jobOpsGroup} = {
      gid = jobOpsGid;
    };

    systemd.tmpfiles.rules = [
      "d ${jobOpsAppDir} 0750 ${jobOpsUser} ${jobOpsGroup} -"
      "d ${jobOpsDataDir} 0750 ${jobOpsUser} ${jobOpsGroup} -"
      "f ${jobOpsDataDir}/jobs.db 0640 ${jobOpsUser} ${jobOpsGroup} -"
      "f ${jobOpsDataDir}/jobs.db-shm 0640 ${jobOpsUser} ${jobOpsGroup} -"
      "f ${jobOpsDataDir}/jobs.db-wal 0640 ${jobOpsUser} ${jobOpsGroup} -"
    ];

    boot.initrd.impermanence.persist.directories = [
      {
        directory = jobOpsAppDir;
        user = jobOpsUser;
        group = jobOpsGroup;
        mode = "0750";
      }
    ];

    home-manager.users.${jobOpsUser} = {
      imports = with config.flake.modules.homeManager; [
        base
        backup
        podman-secrets
        homelab-docker-socket-proxy
        homelab-beszel-agent
        homelab-job-ops
      ];
      home.username = jobOpsUser;
      home.stateVersion = "26.05";
      services.homelab-docker-socket-proxy.port =
        config.flake.meta.reverse-proxy.ports.job-ops-docker-socket-proxy;
      services.homelab-beszel-agent.port = config.flake.meta.reverse-proxy.ports.beszel-agent-job-ops;
    };

    sops.secrets = {
      "job-ops/basic_auth_password" = {
        owner = jobOpsUser;
        group = jobOpsGroup;
      };
      "job-ops/llm_api_key" = {
        owner = jobOpsUser;
        group = jobOpsGroup;
      };
      "job-ops/rxresume_api_key" = {
        owner = jobOpsUser;
        group = jobOpsGroup;
      };
      "job-ops/gmail_oauth_secret" = {
        owner = jobOpsUser;
        group = jobOpsGroup;
      };
      "job-ops/adzuna_api_key" = {
        owner = jobOpsUser;
        group = jobOpsGroup;
      };
      "job-ops/backup_encryption_key" = {
        owner = jobOpsUser;
        group = jobOpsGroup;
        mode = "0640";
      };
    };

    services.caddy.virtualHosts."${hosts.jobs}" = {
      extraConfig = ''
        import auth_protected
        import reverse_proxy_common
        import request_body_default
        reverse_proxy localhost:${toString reverseProxyPort}
      '';
    };
  };

  flake.modules.homeManager.homelab-job-ops = { osConfig, ... }: {
    services.backup.jobs.job-ops = {
      # Uploaded documents, Resume Studio assets and generated PDFs. The
      # database is dumped, it is not in this directory.
      paths = [ jobOpsAppDir ];
      db = {
        type = "sqlite";
        dbPath = "${jobOpsDataDir}/jobs.db";
      };
      schedule = "daily";
      retention = "standard";
      providers = [ "koofr" ];
      encryptionKey = osConfig.sops.secrets."job-ops/backup_encryption_key".path;
    };

    services.podman.enable = true;
    # pasta, not the old job-ops bridge network: Reactive Resume is fetched
    # from host loopback (see jobOpsRxresumeUrl), and a bridge network has no
    # route out to 127.0.0.1. -t replaces the old `ports` entry (the way in
    # for Caddy/Homepage); -T is the way out to host loopback, like the
    # monitoring stack.
    services.podman.containers.job-ops = {
      image = jobOpsImage;
      autoStart = true;
      userNS = "keep-id:uid=0,gid=0";
      network = [
        "pasta:-t,${toString reverseProxyPort}:${toString jobOpsPort},-T,${toString jobOpsRxresumePort}"
      ];

      volumes = [
        "${jobOpsAppDir}:/app/data"
        "${jobOpsDataDir}/jobs.db:/app/data/jobs.db"
        "${jobOpsDataDir}/jobs.db-shm:/app/data/jobs.db-shm"
        "${jobOpsDataDir}/jobs.db-wal:/app/data/jobs.db-wal"
      ];

      environment = {
        TZ = osConfig.time.timeZone;
        MODEL = jobOpsModel;
        LLM_PROVIDER = jobOpsLlmProvider;
        UKVISAJOBS_HEADLESS = "true";
        OPENAI_BASE_URL = jobOpsLlmBaseUrl;
        JOBOPS_PUBLIC_BASE_URL = jobOpsPublicBaseUrl;
        RXRESUME_URL = jobOpsRxresumeUrl;
        GMAIL_OAUTH_CLIENT_ID = jobOpsGmailOauthClientId;
        ADZUNA_APP_ID = jobOpsAdzunaAppId;
        BASIC_AUTH_USER = jobOpsBasicAuthUser;
      };

      secrets = {
        OPENAI_API_KEY = osConfig.sops.secrets."job-ops/llm_api_key".path;
        BASIC_AUTH_PASSWORD = osConfig.sops.secrets."job-ops/basic_auth_password".path;
        RXRESUME_API_KEY = osConfig.sops.secrets."job-ops/rxresume_api_key".path;
        GMAIL_OAUTH_CLIENT_SECRET = osConfig.sops.secrets."job-ops/gmail_oauth_secret".path;
        ADZUNA_APP_KEY = osConfig.sops.secrets."job-ops/adzuna_api_key".path;
      };

      extraConfig = {
        Container = {
          LogDriver = "journald";
          HealthCmd = "curl -f http://localhost:3001/health || exit 1";
          HealthInterval = "30s";
          HealthTimeout = "5s";
          HealthRetries = 3;
          Memory = "2g";
          NoNewPrivileges = true;
        };
      };
    };
  };
}
