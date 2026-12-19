{ config, lib, ... }:
let
  inherit (config.flake.meta) monitoring;

  # Grafana fills these in at query time. The checks below replace them with
  # values that keep the query valid.
  grafanaBuiltins = [
    "__all"
    "__auto"
    "__interval"
    "__range"
    "__rate_interval"
  ];

  # Both functions work on a dashboard file (jq).
  #   queries   every datasource query: panel title, panel type, datasource
  #             type and the expression with the Grafana macros and variables
  #             replaced
  #   undeclared  variables a query or datasource uses without declaring them
  dashboardJq = ''
    def valid:
      gsub("\\$\\{?__(rate_interval|interval|auto)\\}?"; "5m")
      | gsub("\\$\\{?__range\\}?"; "1h")
      | gsub("\\$\\{[a-z_]+(:[a-z]+)?\\}|\\$[a-z_]+"; ".+");

    def queries:
      .panels[]
      | select(.type != "row")
      | . as $p
      | .targets[]
      | { panel: $p.title, type: $p.type, ds: .datasource.type, expr: (.expr | valid) };

    def undeclared:
      ([.. | strings | scan("\\$\\{?([a-z_]+)") | .[0]] | unique)
      - $builtins
      - [.templating.list[].name];
  '';
in
{
  perSystem =
    { pkgs, ... }:
    let
      dashboards = lib.mapAttrs (
        name: d: pkgs.writeText "${name}.json" (builtins.toJSON d)
      ) monitoring.dashboards;
    in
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
      #   dashboards  the structure with jq, the PromQL with promtool and the
      #             LogQL with lokitool. Both parse a query as a rule
      #             expression, so a logs panel's query is wrapped in
      #             count_over_time first. The queries are parsed, not run: a
      #             wrong metric or label name still passes.
      checks."homelab/validate-monitoring" =
        pkgs.runCommand "homelab-validate-monitoring"
          {
            nativeBuildInputs = [
              pkgs.jq
              pkgs.prometheus.cli
              pkgs.grafana-loki
              pkgs.grafana-alloy
              pkgs.dbip-country-lite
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

            # The GeoIP stage opens its database on load.
            sed "s#${monitoring.geoipDbPath}#${pkgs.dbip-country-lite}/share/dbip/dbip-country-lite.mmdb#" \
              ${pkgs.writeText "config.alloy" monitoring.alloyConfig} > config.alloy
            alloy validate config.alloy

            builtins='${builtins.toJSON grafanaBuiltins}'
            for f in ${lib.concatStringsSep " " (lib.attrValues dashboards)}; do
              echo "== dashboard $f" >&2

              jq -e '.uid != null and .title != null' "$f" >/dev/null
              jq -e '[.panels[].id] | length == (unique | length)' "$f" >/dev/null \
                || { echo "duplicate panel ids" >&2; exit 1; }
              jq -e '[.panels[] | select(.type != "row") | (.targets | length) > 0] | all' "$f" >/dev/null \
                || { echo "a panel has no query" >&2; exit 1; }
              undeclared=$(jq -r --argjson builtins "$builtins" '${dashboardJq} undeclared | join(", ")' "$f")
              [ -z "$undeclared" ] || { echo "undeclared variables: $undeclared" >&2; exit 1; }

              # A record name per query: promtool only warns about duplicates, and the warning is noise.
              jq '${dashboardJq}
                  { groups: [ { name: "dashboard", rules: [ [ queries | select(.ds == "prometheus") ]
                      | to_entries[] | { record: "dashboard:query\(.key)", expr: .value.expr } ] } ] }' "$f" > prom-rules.json
              jq '${dashboardJq}
                  { groups: [ { name: "dashboard", rules: [ [ queries | select(.ds == "loki") ]
                      | to_entries[]
                      | { record: "dashboard:query\(.key)",
                          expr: (.value | if .type == "logs" then "count_over_time(" + .expr + " [1m])" else .expr end) } ] } ] }' "$f" > loki-rules.json

              promtool check rules prom-rules.json
              lokitool rules check loki-rules.json
            done

            touch $out
          '';
    };
}
