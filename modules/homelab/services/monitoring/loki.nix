{ config, ... }:
let
  inherit (config.flake.meta.monitoring)
    appDir
    user
    group
    ;
  inherit (config.flake.lib.monitoring) loopback;
  lokiPort = config.flake.meta.reverse-proxy.ports.loki;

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
in
{
  flake.meta.monitoring.lokiConfig = lokiConfig;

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

  flake.modules.homeManager.homelab-monitoring =
    { osConfig, pkgs, ... }:
    let
      lokiConfigFile = pkgs.writeText "loki.yml" (builtins.toJSON lokiConfig);
    in
    {
      systemd.user.tmpfiles.rules = [
        "d ${appDir}/loki 0750 ${user} ${group} -"
      ];

      services.podman.containers.loki = {
        image = "docker.io/grafana/loki:3.7.11";
        autoStart = true;
        userNS = "keep-id:uid=10001,gid=10001";
        ports = [ "127.0.0.1:${toString lokiPort}:${toString lokiPort}" ];

        environment.TZ = osConfig.time.timeZone;

        volumes = [
          "${appDir}/loki:/loki"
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
    };
}
