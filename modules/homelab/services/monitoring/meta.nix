{ lib, ... }:
{
  options.flake.meta.monitoring = lib.mkOption {
    type = lib.types.submodule {
      options = {
        user = lib.mkOption {
          type = lib.types.str;
          description = "System user running the monitoring stack.";
        };
        group = lib.mkOption {
          type = lib.types.str;
          description = "Primary group of the monitoring user.";
        };
        appDir = lib.mkOption {
          type = lib.types.str;
          description = "State directory of the monitoring stack.";
        };
        alloyPort = lib.mkOption {
          type = lib.types.int;
          description = "Alloy's own UI and metrics port, scraped by Prometheus.";
        };
        crowdsecMetricsPort = lib.mkOption {
          type = lib.types.int;
          description = "CrowdSec's metrics listener (loopback only).";
        };
        geoipDbPath = lib.mkOption {
          type = lib.types.str;
          description = "Path of the country database inside the Alloy container.";
        };
        alloyConfig = lib.mkOption {
          type = lib.types.lines;
          description = "Alloy pipeline.";
        };
        lokiConfig = lib.mkOption {
          type = lib.types.attrs;
          description = "Loki configuration.";
        };
        prometheusConfig = lib.mkOption {
          type = lib.types.attrs;
          description = "Prometheus configuration.";
        };
        alertRules = lib.mkOption {
          type = lib.types.attrs;
          description = "Prometheus alert rules.";
        };
        dashboards = lib.mkOption {
          type = lib.types.attrsOf lib.types.attrs;
          default = { };
          description = "Grafana dashboards by file name.";
        };
      };
    };
    description = "Monitoring stack shared configuration, also read by the homelab/validate-monitoring check.";
  };
}
