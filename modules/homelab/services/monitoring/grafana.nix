{ config, lib, ... }:
let
  inherit (config.flake.meta.monitoring)
    appDir
    user
    group
    ;
  inherit (config.flake.lib.monitoring) loopback;
  hosts = config.flake.meta.reverse-proxy.hosts;
  ports = config.flake.meta.reverse-proxy.ports;

  grafanaPort = ports.grafana;
  grafanaContainerPort = 3000;
  prometheusPort = ports.prometheus;
  lokiPort = ports.loki;

  grafanaOidcClientId = config.flake.meta.oidc-clients.grafana.clientId;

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

  # Defined in dashboards/. Grafana reads the files from this directory; one
  # file per dashboard is mounted into it (see the grafana container).
  dashboards = config.flake.meta.monitoring.dashboards;
  dashboardsDir = "/etc/grafana/dashboards";

  dashboardsProviderConfig = {
    apiVersion = 1;
    providers = [
      {
        name = "homelab";
        folder = "Homelab";
        type = "file";
        # The files are the source of truth: a rename or removal in Nix removes
        # the dashboard, and edits made in the UI cannot be saved over them.
        disableDeletion = false;
        allowUiUpdates = false;
        options.path = dashboardsDir;
      }
    ];
  };
in
{
  # 127.0.0.1, not localhost, in the three homepage entries (here, prometheus.nix
  # and loki.nix): the containers publish on IPv4 loopback only, and pasta resets
  # connections the Homepage container makes to ::1. dockerServer is the entry
  # that declares the docker-socket-proxy port, so all three show their
  # container's state.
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
    sops.secrets = {
      # Same value as authelia_oidc/grafana, which Authelia stores hashed.
      "monitoring/oidc_client_secret" = {
        key = "authelia_oidc/grafana";
        owner = user;
        inherit group;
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
        import request_body_default
        reverse_proxy 127.0.0.1:${toString grafanaPort}
      '';
    };
  };

  flake.modules.homeManager.homelab-monitoring =
    { osConfig, pkgs, ... }:
    let
      datasourcesConfigFile = pkgs.writeText "datasources.yml" (builtins.toJSON datasourcesConfig);
      dashboardsProviderFile = pkgs.writeText "dashboards.yml" (builtins.toJSON dashboardsProviderConfig);
      dashboardFiles = lib.mapAttrs (
        name: dashboard: pkgs.writeText "${name}.json" (builtins.toJSON dashboard)
      ) dashboards;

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
      systemd.user.tmpfiles.rules = [
        "d ${appDir}/grafana 0750 ${user} ${group} -"
        "d ${appDir}/grafana/data 0750 ${user} ${group} -"
      ];

      services.podman.containers.grafana = {
        image = "docker.io/grafana/grafana:13.4.1";
        autoStart = true;
        userNS = "keep-id:uid=472,gid=0";
        network = [ "pasta:-T,${toString prometheusPort},-T,${toString lokiPort}" ];
        ports = [ "127.0.0.1:${toString grafanaPort}:${toString grafanaContainerPort}" ];

        volumes = [
          "${appDir}/grafana/data:/var/lib/grafana"
          "${datasourcesConfigFile}:/etc/grafana/provisioning/datasources/datasources.yml:ro"
          "${dashboardsProviderFile}:/etc/grafana/provisioning/dashboards/dashboards.yml:ro"
        ]
        # One mount per file: a symlink farm would not resolve in the container.
        ++ lib.mapAttrsToList (name: file: "${file}:${dashboardsDir}/${name}.json:ro") dashboardFiles;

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
    };
}
