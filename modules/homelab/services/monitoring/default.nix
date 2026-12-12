{
  config,
  ...
}:
let
  monitoringUid = 906;
  monitoringGid = 906;
  monitoringUser = "monitoring";
  monitoringGroup = "monitoring";
  monitoringAppDir = "/var/lib/podman/monitoring";

  hosts = config.flake.meta.reverse-proxy.hosts;
  ports = config.flake.meta.reverse-proxy.ports;

  # Every container uses pasta networking, like the Beszel hub: the stack talks
  # over host loopback. Published ports (`ports`) are the way in, and the
  # `-T` entries in `network` are the way out (container loopback -> host
  # loopback). A bridge network has no such way out, so it could not scrape
  # CrowdSec, which only listens on 127.0.0.1.
  grafanaPort = ports.grafana;
  grafanaContainerPort = 3000;
  prometheusPort = ports.prometheus;
  lokiPort = ports.loki;
  podmanExporterPort = ports.podman-exporter;
  # Alloy's own UI and metrics. Nothing reaches it, so it is not published.
  alloyPort = 12345;
  # CrowdSec's metrics listener (security/crowdsec.nix). Loopback only.
  crowdsecMetricsPort = 6060;

  grafanaOidcClientId = config.flake.meta.oidc-clients.grafana.clientId;

  loopback = port: "http://127.0.0.1:${toString port}";

  prometheusConfig = {
    global = {
      scrape_interval = "15s";
      evaluation_interval = "15s";
    };
    rule_files = [ "/etc/prometheus/alert-rules.yml" ];
    scrape_configs = [
      {
        job_name = "prometheus";
        static_configs = [ { targets = [ "127.0.0.1:${toString prometheusPort}" ]; } ];
      }
      {
        job_name = "podman";
        static_configs = [ { targets = [ "127.0.0.1:${toString podmanExporterPort}" ]; } ];
      }
      {
        job_name = "crowdsec";
        static_configs = [ { targets = [ "127.0.0.1:${toString crowdsecMetricsPort}" ]; } ];
      }
    ];
  };

  # The podman exporter only sees this user's containers (each service runs
  # under its own user), so the container rules cover the monitoring stack.
  # Host disk space is not covered here: there is no node exporter, and Beszel
  # alerts on it.
  alertRules = {
    groups = [
      {
        name = "container_health";
        rules = [
          {
            alert = "ContainerDown";
            expr = "up == 0";
            for = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "{{ $labels.job }} target {{ $labels.instance }} is down";
              description = "Prometheus could not scrape the target for more than 5 minutes";
            };
          }
        ];
      }
      {
        name = "resource_usage";
        rules = [
          {
            alert = "HighCPUUsage";
            expr = "(rate(podman_container_cpu_seconds_total[5m]) * on(id) group_left(name) podman_container_info) > 0.8";
            for = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "High CPU usage in container {{ $labels.name }}";
              description = "CPU usage is above 80% of a core for 5 minutes";
            };
          }
          {
            alert = "HighMemoryUsage";
            expr = "((podman_container_mem_usage_bytes / podman_container_mem_limit_bytes) * on(id) group_left(name) podman_container_info) > 0.85";
            for = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "High memory usage in container {{ $labels.name }}";
              description = "Memory usage is above 85% of the container limit for 5 minutes";
            };
          }
        ];
      }
    ];
  };

  datasourcesConfig = {
    apiVersion = 1;
    datasources = [
      {
        name = "Prometheus";
        type = "prometheus";
        url = loopback prometheusPort;
        isDefault = true;
      }
      {
        name = "Loki";
        type = "loki";
        url = loopback lokiPort;
        isDefault = false;
      }
    ];
  };

  lokiConfig = {
    auth_enabled = false;
    server.http_listen_port = lokiPort;
    common = {
      instance_addr = "127.0.0.1";
      path_prefix = "/loki";
      replication_factor = 1;
      ring.kvstore.store = "inmemory";
      storage.filesystem = {
        chunks_directory = "/loki/chunks";
        rules_directory = "/loki/rules";
      };
    };
    schema_config.configs = [
      {
        from = "2026-06-01";
        store = "tsdb";
        object_store = "filesystem";
        schema = "v13";
        index = {
          prefix = "index_";
          period = "24h";
        };
      }
    ];
    # retention_period only marks data as expired; the compactor deletes it.
    limits_config.retention_period = "30d";
    compactor = {
      working_directory = "/loki/retention";
      retention_enabled = true;
      delete_request_store = "filesystem";
    };
  };

  # Container logs reach the journal through podman's journald log driver,
  # which tags each entry with CONTAINER_NAME. The entries of the host's own
  # units have no such field and are dropped.
  alloyConfig = ''
    logging {
      level  = "info"
      format = "logfmt"
    }

    loki.relabel "containers" {
      forward_to = []

      rule {
        source_labels = ["__journal_container_name"]
        regex         = ".+"
        action        = "keep"
      }

      rule {
        source_labels = ["__journal_container_name"]
        target_label  = "container"
      }

      rule {
        source_labels = ["__journal__hostname"]
        target_label  = "hostname"
      }

      // Each service user runs its own podman: the Dawarich and Homepage users both run
      // homelab-beszel-agent, so the container name alone does not tell their logs apart.
      rule {
        source_labels = ["__journal__uid"]
        target_label  = "service_uid"
      }
    }

    loki.source.journal "containers" {
      forward_to    = [loki.write.default.receiver]
      relabel_rules = loki.relabel.containers.rules
      path          = "/var/log/journal"
    }

    loki.write "default" {
      endpoint {
        url = "${loopback lokiPort}/loki/api/v1/push"
      }
    }
  '';

in
{
  # Shared with the homelab/validate-monitoring check.
  flake.lib.monitoring = {
    inherit
      prometheusConfig
      alertRules
      lokiConfig
      alloyConfig
      ;
  };

  # 127.0.0.1, not localhost, in the three entries below: the containers
  # publish on IPv4 loopback only, and pasta resets connections the Homepage
  # container makes to ::1. dockerServer is the entry that declares the
  # docker-socket-proxy port, so all three show their container's state.
  flake.meta.homepage.services.grafana = {
    category = "Monitoring";
    name = "Grafana";
    description = "Metrics & Dashboards";
    icon = "grafana.png";
    href = "https://${hosts.grafana}";
    siteMonitor = "${loopback grafanaPort}/api/health";
    container = "grafana";
    dockerServer = "grafana";
    dockerSocketProxyPort = ports.monitoring-docker-socket-proxy;
    pingPort = grafanaPort;
  };

  # Prometheus and Loki have no web login, so they are not behind Caddy and
  # have no link.
  flake.meta.homepage.services.prometheus = {
    category = "Monitoring";
    name = "Prometheus";
    description = "Metrics Storage";
    icon = "prometheus.png";
    siteMonitor = "${loopback prometheusPort}/-/healthy";
    widget = {
      type = "prometheus";
      url = loopback prometheusPort;
    };
    container = "prometheus";
    dockerServer = "grafana";
    pingPort = prometheusPort;
  };

  flake.meta.homepage.services.loki = {
    category = "Monitoring";
    name = "Loki";
    description = "Log Aggregation";
    icon = "grafana.png";
    siteMonitor = "${loopback lokiPort}/ready";
    container = "loki";
    dockerServer = "grafana";
    pingPort = lokiPort;
  };

  flake.meta.oidc-clients.grafana = {
    clientId = "grafana";
    clientName = "Grafana";
    # Grafana gives every user it lets in the Admin role (see
    # GF_USERS_AUTO_ASSIGN_ORG_ROLE below), so this policy is the only access
    # rule.
    policy = "admin-only";
    redirectUris = [ "https://${hosts.grafana}/login/generic_oauth" ];
    extraYamlLines = [
      ''token_endpoint_auth_method: "client_secret_basic"''
      "require_pkce: true"
      ''pkce_challenge_method: "S256"''
    ];
  };

  flake.modules.nixos.homelab-monitoring = {
    users.users.${monitoringUser} = {
      uid = monitoringUid;
      isSystemUser = true;
      group = monitoringGroup;
      extraGroups = [
        # Alloy reads the journal (see its GroupAdd).
        "systemd-journal"
        "homelab-users"
      ];
      createHome = true;
      home = "/var/lib/${monitoringUser}";
      autoSubUidGidRange = true;
      linger = true;
    };

    users.groups.${monitoringGroup} = {
      gid = monitoringGid;
    };

    systemd.tmpfiles.rules = [
      "d ${monitoringAppDir} 0750 ${monitoringUser} ${monitoringGroup} -"
      # Alloy bind mounts it, and journald only keeps a persistent journal
      # (Storage=auto) where this directory exists. Same mode as systemd's own
      # tmpfiles rule for it.
      "d /var/log/journal 2755 root systemd-journal -"
    ];

    boot.initrd.impermanence.persist.directories = [
      {
        directory = monitoringAppDir;
        user = monitoringUser;
        group = monitoringGroup;
        mode = "0750";
      }
    ];

    home-manager.users.${monitoringUser} = {
      home.username = monitoringUser;
      home.stateVersion = "26.05";
      imports = with config.flake.modules.homeManager; [
        base
        backup
        podman-secrets
        # The podman exporter reads this user's podman socket.
        homelab-podman-socket
        homelab-docker-socket-proxy
        homelab-beszel-agent
        homelab-monitoring
      ];
      services.homelab-docker-socket-proxy.port = ports.monitoring-docker-socket-proxy;
      services.homelab-beszel-agent.port = ports.beszel-agent-monitoring;
    };

    sops.secrets = {
      # Same value as authelia_oidc/grafana, which Authelia stores hashed.
      "monitoring/oidc_client_secret" = {
        key = "authelia_oidc/grafana";
        owner = monitoringUser;
        group = monitoringGroup;
      };
      "monitoring/backup_encryption_key" = {
        owner = monitoringUser;
        group = monitoringGroup;
        mode = "0640";
      };
      "authelia_oidc/grafana" = {
        owner = config.flake.meta.users.authelia.name;
        group = config.flake.meta.users.authelia.primaryGroup;
        restartUnits = [ "authelia-default.service" ];
      };
    };

    # Grafana signs users in through its own OIDC client; forward-auth in front
    # keeps it behind Authelia's two-factor login even if that is misconfigured.
    # 127.0.0.1, not localhost: the container is published on IPv4 loopback only.
    services.caddy.virtualHosts."${hosts.grafana}" = {
      extraConfig = ''
        import auth_protected
        import reverse_proxy_common
        reverse_proxy 127.0.0.1:${toString grafanaPort}
      '';
    };
  };

  flake.modules.homeManager.homelab-monitoring =
    { osConfig, pkgs, ... }:
    let
      prometheusConfigFile = pkgs.writeText "prometheus.yml" (builtins.toJSON prometheusConfig);
      alertRulesFile = pkgs.writeText "alert-rules.yml" (builtins.toJSON alertRules);
      datasourcesConfigFile = pkgs.writeText "datasources.yml" (builtins.toJSON datasourcesConfig);
      lokiConfigFile = pkgs.writeText "loki.yml" (builtins.toJSON lokiConfig);
      alloyConfigFile = pkgs.writeText "config.alloy" alloyConfig;

      grafanaOidcEnv = {
        GF_AUTH_GENERIC_OAUTH_ENABLED = "true";
        GF_AUTH_GENERIC_OAUTH_NAME = "Authelia";
        GF_AUTH_GENERIC_OAUTH_CLIENT_ID = grafanaOidcClientId;
        GF_AUTH_GENERIC_OAUTH_SCOPES = "openid profile email";
        GF_AUTH_GENERIC_OAUTH_AUTH_URL = "https://${hosts.auth}/api/oidc/authorization";
        GF_AUTH_GENERIC_OAUTH_TOKEN_URL = "https://${hosts.auth}/api/oidc/token";
        GF_AUTH_GENERIC_OAUTH_API_URL = "https://${hosts.auth}/api/oidc/userinfo";
        # Matches the Authelia client: client_secret_basic and PKCE.
        GF_AUTH_GENERIC_OAUTH_AUTH_STYLE = "InHeader";
        GF_AUTH_GENERIC_OAUTH_USE_PKCE = "true";
        GF_AUTH_GENERIC_OAUTH_LOGIN_ATTRIBUTE_PATH = "preferred_username";
        GF_AUTH_GENERIC_OAUTH_NAME_ATTRIBUTE_PATH = "name";
        GF_AUTH_GENERIC_OAUTH_ALLOW_SIGN_UP = "true";
        GF_AUTH_GENERIC_OAUTH_AUTO_LOGIN = "true";
      };
    in
    {
      xdg.configFile."containers/storage.conf".text = ''
        [storage]
        graphroot = "${monitoringAppDir}/containers"
      '';

      systemd.user.tmpfiles.rules = [
        "d ${monitoringAppDir}/grafana 0750 ${monitoringUser} ${monitoringGroup} -"
        "d ${monitoringAppDir}/grafana/data 0750 ${monitoringUser} ${monitoringGroup} -"
        "d ${monitoringAppDir}/prometheus 0750 ${monitoringUser} ${monitoringGroup} -"
        "d ${monitoringAppDir}/prometheus/data 0750 ${monitoringUser} ${monitoringGroup} -"
        "d ${monitoringAppDir}/loki 0750 ${monitoringUser} ${monitoringGroup} -"
        "d ${monitoringAppDir}/alloy 0750 ${monitoringUser} ${monitoringGroup} -"
        "d ${monitoringAppDir}/alloy/data 0750 ${monitoringUser} ${monitoringGroup} -"
      ];

      # Dashboards and users live in Grafana's SQLite database; the datasources
      # are provisioned from this file. The dump is a consistent copy of the
      # live database.
      services.backup.jobs.grafana = {
        db = {
          type = "sqlite";
          dbPath = "${monitoringAppDir}/grafana/data/grafana.db";
        };
        schedule = "weekly";
        retention = "extended";
        providers = [ "koofr" ];
        encryptionKey = osConfig.sops.secrets."monitoring/backup_encryption_key".path;
      };

      services.podman.enable = true;

      services.podman.containers.prometheus = {
        image = "docker.io/prom/prometheus:v3.16.0";
        autoStart = true;
        userNS = "keep-id:uid=65534,gid=65534";
        network = [ "pasta:-T,${toString podmanExporterPort},-T,${toString crowdsecMetricsPort}" ];
        ports = [ "127.0.0.1:${toString prometheusPort}:9090" ];

        environment.TZ = osConfig.time.timeZone;

        volumes = [
          "${monitoringAppDir}/prometheus/data:/prometheus"
          "${prometheusConfigFile}:/etc/prometheus/prometheus.yml:ro"
          "${alertRulesFile}:/etc/prometheus/alert-rules.yml:ro"
        ];

        exec = "--config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/prometheus --storage.tsdb.retention.time=30d";

        extraConfig = {
          Unit = {
            After = [ "systemd-tmpfiles-setup.service" ];
            Wants = [ "systemd-tmpfiles-setup.service" ];
          };
          Container = {
            LogDriver = "journald";
            NoNewPrivileges = true;
          };
        };
      };

      services.podman.containers.podman-exporter = {
        image = "quay.io/navidys/prometheus-podman-exporter:v1.21.2";
        autoStart = true;
        userNS = "keep-id";
        user = "%U";
        group = "%G";
        ports = [ "127.0.0.1:${toString podmanExporterPort}:9882" ];

        environment = {
          TZ = osConfig.time.timeZone;
          CONTAINER_HOST = "unix:///run/podman/podman.sock";
          XDG_CONFIG_HOME = "/tmp";
        };

        # This user's socket, not /run/podman/podman.sock (root's).
        volumes = [
          "%t/podman/podman.sock:/run/podman/podman.sock:ro"
        ];

        extraConfig = {
          # The unit bind-mounts the user's podman socket, so it must wait until the socket is
          # listening (same as docker-socket-proxy).
          Unit = {
            After = [
              "systemd-tmpfiles-setup.service"
              "podman.socket"
            ];
            Wants = [ "systemd-tmpfiles-setup.service" ];
            Requires = [ "podman.socket" ];
          };
          Container = {
            LogDriver = "journald";
            SecurityLabelDisable = true;
            NoNewPrivileges = true;
          };
        };
      };

      services.podman.containers.grafana = {
        image = "docker.io/grafana/grafana:13.3.2";
        autoStart = true;
        userNS = "keep-id:uid=472,gid=0";
        network = [ "pasta:-T,${toString prometheusPort},-T,${toString lokiPort}" ];
        ports = [ "127.0.0.1:${toString grafanaPort}:${toString grafanaContainerPort}" ];

        volumes = [
          "${monitoringAppDir}/grafana/data:/var/lib/grafana"
          "${datasourcesConfigFile}:/etc/grafana/provisioning/datasources/datasources.yml:ro"
        ];

        environment = {
          TZ = osConfig.time.timeZone;
          GF_SERVER_ROOT_URL = "https://${hosts.grafana}";
          GF_USERS_ALLOW_SIGN_UP = "false";
          # Authelia only lets the admin group in (policy admin-only), so every
          # user that gets in is an admin. The client has no groups scope to
          # map roles from, and a role_attribute_path constant ('Admin') loses
          # its quotes in the quadlet's Environment=.
          GF_USERS_AUTO_ASSIGN_ORG_ROLE = "Admin";
          # Sign-in is Authelia only. Without these, Grafana's built-in admin
          # account (default password admin) would also accept a login or an
          # API call with basic auth. To get a local login back, drop both and
          # reset the password with `grafana cli admin reset-admin-password`.
          GF_AUTH_DISABLE_LOGIN_FORM = "true";
          GF_AUTH_BASIC_ENABLED = "false";
        }
        // grafanaOidcEnv;

        secrets.GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET =
          osConfig.sops.secrets."monitoring/oidc_client_secret".path;

        extraConfig = {
          Unit = {
            After = [ "systemd-tmpfiles-setup.service" ];
            Wants = [ "systemd-tmpfiles-setup.service" ];
          };
          Container = {
            LogDriver = "journald";
            NoNewPrivileges = true;
          };
        };
      };

      services.podman.containers.loki = {
        image = "docker.io/grafana/loki:3.7.11";
        autoStart = true;
        userNS = "keep-id:uid=10001,gid=10001";
        ports = [ "127.0.0.1:${toString lokiPort}:${toString lokiPort}" ];

        environment.TZ = osConfig.time.timeZone;

        volumes = [
          "${monitoringAppDir}/loki:/loki"
          "${lokiConfigFile}:/etc/loki/config.yml:ro"
        ];

        # The image reads /etc/loki/local-config.yaml unless told otherwise.
        exec = "-config.file=/etc/loki/config.yml";

        extraConfig = {
          Unit = {
            After = [ "systemd-tmpfiles-setup.service" ];
            Wants = [ "systemd-tmpfiles-setup.service" ];
          };
          Container = {
            LogDriver = "journald";
            NoNewPrivileges = true;
          };
        };
      };

      services.podman.containers.alloy = {
        image = "docker.io/grafana/alloy:v1.21.3";
        autoStart = true;
        userNS = "keep-id:uid=0,gid=0";
        network = [ "pasta:-T,${toString lokiPort}" ];

        environment.TZ = osConfig.time.timeZone;

        volumes = [
          "${monitoringAppDir}/alloy/data:/var/lib/alloy"
          "${alloyConfigFile}:/etc/alloy/config.alloy:ro"
          "/var/log/journal:/var/log/journal:ro"
          "/etc/machine-id:/etc/machine-id:ro"
        ];

        exec = "run --server.http.listen-addr=0.0.0.0:${toString alloyPort} --storage.path=/var/lib/alloy/data /etc/alloy/config.alloy";

        extraConfig = {
          Unit = {
            After = [ "systemd-tmpfiles-setup.service" ];
            Wants = [ "systemd-tmpfiles-setup.service" ];
          };
          Container = {
            LogDriver = "journald";
            # Rootless containers drop the user's supplementary groups. The
            # journal is only readable by systemd-journal.
            GroupAdd = "keep-groups";
            NoNewPrivileges = true;
          };
        };
      };
    };
}
