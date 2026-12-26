{ config, ... }:
let
  inherit (config.flake.meta.monitoring)
    appDir
    alloyPort
    crowdsecMetricsPort
    user
    group
    ;
  inherit (config.flake.lib.monitoring) loopback;
  ports = config.flake.meta.reverse-proxy.ports;

  prometheusPort = ports.prometheus;
  podmanExporterPort = ports.podman-exporter;
  nodeExporterPort = ports.node-exporter;
  alertmanagerPort = ports.alertmanager;

  prometheusConfig = {
    global = {
      scrape_interval = "15s";
      evaluation_interval = "15s";
    };
    rule_files = [ "/etc/prometheus/alert-rules.yml" ];
    alerting.alertmanagers = [
      { static_configs = [ { targets = [ "127.0.0.1:${toString alertmanagerPort}" ]; } ]; }
    ];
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
      {
        job_name = "alloy";
        static_configs = [ { targets = [ "127.0.0.1:${toString alloyPort}" ]; } ];
      }
      {
        # Host metrics. The dashboards select this job by name.
        job_name = "node";
        static_configs = [ { targets = [ "127.0.0.1:${toString nodeExporterPort}" ]; } ];
      }
    ];
  };
in
{
  flake.meta.monitoring.prometheusConfig = prometheusConfig;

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

  flake.modules.nixos.homelab-monitoring = {
    # Host metrics, on loopback: Prometheus reaches it through the pasta
    # forward of the prometheus container.
    services.prometheus.exporters.node = {
      enable = true;
      listenAddress = "127.0.0.1";
      port = nodeExporterPort;
      # The overview dashboard shows the failed units.
      enabledCollectors = [ "systemd" ];
    };
  };

  flake.modules.homeManager.homelab-monitoring =
    { osConfig, pkgs, ... }:
    let
      prometheusConfigFile = pkgs.writeText "prometheus.yml" (builtins.toJSON prometheusConfig);
      alertRulesFile = pkgs.writeText "alert-rules.yml" (
        builtins.toJSON config.flake.meta.monitoring.alertRules
      );
    in
    {
      systemd.user.tmpfiles.rules = [
        "d ${appDir}/prometheus 0750 ${user} ${group} -"
        "d ${appDir}/prometheus/data 0750 ${user} ${group} -"
      ];

      services.podman.containers.prometheus = {
        image = "docker.io/prom/prometheus:v3.17.0";
        autoStart = true;
        userNS = "keep-id:uid=65534,gid=65534";
        network = [
          "pasta:-T,${toString podmanExporterPort},-T,${toString crowdsecMetricsPort},-T,${toString nodeExporterPort},-T,${toString alloyPort},-T,${toString alertmanagerPort}"
        ];
        ports = [ "127.0.0.1:${toString prometheusPort}:9090" ];

        environment.TZ = osConfig.time.timeZone;

        volumes = [
          "${appDir}/prometheus/data:/prometheus"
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
        image = "quay.io/navidys/prometheus-podman-exporter:v2.1.0";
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
    };
}
