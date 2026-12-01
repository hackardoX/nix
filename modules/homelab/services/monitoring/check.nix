{ config, ... }:
let
  inherit (config.flake.lib) monitoring;
in
{
  perSystem =
    { pkgs, ... }:
    {
      # Runs each upstream tool on the file the monitoring module generates, so
      # a bad rule, a stale option or a config the service rejects fails here
      # and not when the container starts. The container images pin their own
      # versions; these are the nixpkgs ones, close enough for the config
      # schema.
      #   promtool  rules, and the Prometheus config. Its rule_files path is
      #             the container's, so it is rewritten to the build dir
      #   loki      -verify-config
      #   alloy     validate
      checks."homelab/validate-monitoring" =
        pkgs.runCommand "homelab-validate-monitoring"
          {
            nativeBuildInputs = [
              pkgs.prometheus.cli
              pkgs.grafana-loki
              pkgs.grafana-alloy
            ];
          }
          ''
            set -euo pipefail
            cp ${pkgs.writeText "alert-rules.yml" (builtins.toJSON monitoring.alertRules)} alert-rules.yml
            sed "s#/etc/prometheus/#$PWD/#" \
              ${pkgs.writeText "prometheus.yml" (builtins.toJSON monitoring.prometheusConfig)} > prometheus.yml

            promtool check rules alert-rules.yml
            promtool check config prometheus.yml

            loki -config.file=${pkgs.writeText "loki.yml" (builtins.toJSON monitoring.lokiConfig)} -verify-config

            alloy validate ${pkgs.writeText "config.alloy" monitoring.alloyConfig}

            touch $out
          '';
    };
}
