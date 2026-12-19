{ config, ... }:
let
  inherit (config.flake.lib.grafana)
    dashboard
    dsVariable
    lokiLabelVariable
    okUntilOne
    prom
    lk
    caddyAccess
    caddyBots
    caddyHumans
    ;

  # The container/unit/search/level selection shared by the explorer panels.
  selected = ''{hostname=~".+", container=~"$container", unit=~"$unit"} |~ "(?i)''${search:regex}" | detected_level=~"$level"'';

  logsExplorer = dashboard {
    uid = "homelab-logs";
    title = "Logs Explorer";
    tags = [ "logs" ];
    from = "now-1h";
    variables = [
      (dsVariable "ds_prometheus" "Prometheus" "prometheus")
      (dsVariable "ds_loki" "Loki" "loki")
      (lokiLabelVariable "container" "Container")
      (lokiLabelVariable "unit" "Unit")
      {
        name = "search";
        label = "Search";
        type = "textbox";
        query = "";
        current = {
          text = "";
          value = "";
        };
      }
      {
        name = "level";
        label = "Level";
        type = "custom";
        query = "debug,info,warn,error,critical,fatal,unknown";
        multi = true;
        includeAll = true;
        allValue = ".*";
        current = {
          selected = true;
          text = [ "All" ];
          value = [ "$__all" ];
        };
      }
    ];
    rows = [
      {
        h = 6;
        panels = [
          (lk.timeseries {
            title = "Volume";
            w = 24;
            bars = true;
            extra.queryType = "range";
            targets = [
              {
                expr = "sum by (container, unit) (count_over_time(${selected} [$__auto]))";
                legend = "{{container}}{{unit}}";
              }
            ];
          })
        ];
      }
      {
        h = 14;
        panels = [
          (lk.logs {
            title = "Logs";
            w = 24;
            description = "Container and unit pickers are combined with AND: pick one or the other.";
            expr = selected;
          })
        ];
      }
      {
        title = "Caddy access log";
        h = 4;
        panels = [
          (lk.stat {
            title = "Requests";
            w = 8;
            extra.queryType = "instant";
            expr = "sum(count_over_time(${caddyAccess} [$__range])) or vector(0)";
          })
          (lk.stat {
            title = "5xx responses";
            w = 8;
            steps = okUntilOne;
            extra.queryType = "instant";
            expr = ''sum(count_over_time(${caddyAccess} | json status="status" | status >= 500 [$__range])) or vector(0)'';
          })
          (lk.stat {
            title = "4xx responses";
            w = 8;
            extra.queryType = "instant";
            expr = ''sum(count_over_time(${caddyAccess} | json status="status" | status >= 400 | status < 500 [$__range])) or vector(0)'';
          })
        ];
      }
      {
        h = 8;
        panels = [
          (lk.timeseries {
            title = "Requests per second by status";
            w = 24;
            bars = true;
            unit = "reqps";
            extra.queryType = "range";
            targets = [
              {
                expr = ''sum by (status) (rate(${caddyAccess} | json status="status" [$__auto]))'';
                legend = "{{status}}";
              }
            ];
          })
        ];
      }
      {
        h = 8;
        panels = [
          (lk.bargauge {
            title = "Top hosts";
            w = 12;
            extra.queryType = "instant";
            targets = [
              {
                expr = ''topk(10, sum by (host) (count_over_time(${caddyAccess} | json host="request.host" [$__range])))'';
                legend = "{{host}}";
              }
            ];
          })
          (lk.bargauge {
            title = "Top client IPs";
            w = 12;
            extra.queryType = "instant";
            targets = [
              {
                expr = ''topk(10, sum by (client_ip) (count_over_time(${caddyAccess} | json client_ip="request.client_ip" [$__range])))'';
                legend = "{{client_ip}}";
              }
            ];
          })
        ];
      }
      {
        h = 10;
        panels = [
          (lk.logs {
            title = "Access log";
            w = 24;
            expr = ''${caddyAccess} |~ "(?i)''${search:regex}" | json status="status", method="request.method", host="request.host", uri="request.uri", client_ip="request.client_ip" | line_format "{{.status}} {{.method}} {{.host}}{{.uri}} {{.client_ip}}"'';
          })
        ];
      }
      {
        title = "Bots (by User-Agent)";
        h = 4;
        panels = [
          (lk.stat {
            title = "Bot requests";
            w = 8;
            extra.queryType = "instant";
            expr = "sum(count_over_time(${caddyBots} [$__range])) or vector(0)";
          })
          (lk.stat {
            title = "Other requests";
            w = 8;
            extra.queryType = "instant";
            expr = "sum(count_over_time(${caddyHumans} [$__range])) or vector(0)";
          })
          (lk.stat {
            title = "Bot 4xx responses";
            w = 8;
            description = "Probing: bots asking for pages that do not exist.";
            extra.queryType = "instant";
            expr = ''sum(count_over_time(${caddyBots} | json status="status" | status >= 400 | status < 500 [$__range])) or vector(0)'';
          })
        ];
      }
      {
        h = 8;
        panels = [
          (lk.timeseries {
            title = "Bots vs other requests";
            w = 12;
            bars = true;
            extra.queryType = "range";
            targets = [
              {
                expr = "sum(count_over_time(${caddyBots} [$__auto]))";
                legend = "bots";
              }
              {
                expr = "sum(count_over_time(${caddyHumans} [$__auto]))";
                legend = "other";
              }
            ];
          })
          (lk.bargauge {
            title = "Top bot User-Agents";
            w = 6;
            extra.queryType = "instant";
            targets = [
              {
                expr = "topk(10, sum by (ua) (count_over_time(${caddyBots} [$__range])))";
                legend = "{{ua}}";
              }
            ];
          })
          (lk.bargauge {
            title = "Top bot IPs";
            w = 6;
            extra.queryType = "instant";
            targets = [
              {
                expr = ''topk(10, sum by (client_ip) (count_over_time(${caddyBots} | json client_ip="request.client_ip" [$__range])))'';
                legend = "{{client_ip}}";
              }
            ];
          })
        ];
      }
      {
        h = 10;
        panels = [
          (lk.logs {
            title = "Bot requests";
            w = 24;
            description = "Every request whose User-Agent looks like a bot. The Search box filters it.";
            expr = ''${caddyBots} |~ "(?i)''${search:regex}" | json status="status", method="request.method", host="request.host", uri="request.uri", client_ip="request.client_ip" | line_format "{{.status}} {{.method}} {{.host}}{{.uri}} {{.client_ip}} {{.ua}}"'';
          })
        ];
      }
      {
        title = "Bot behaviour detected by CrowdSec";
        h = 7;
        panels = [
          (prom.stat {
            title = "HTTP scenario overflows";
            w = 6;
            description = "Clients that crawled, probed or scanned Caddy enough to trip a CrowdSec http scenario. Counts detections, not requests.";
            expr = ''sum(increase(cs_bucket_overflowed_total{name=~"crowdsecurity/http-.*"}[$__range])) or vector(0)'';
          })
          (prom.bargauge {
            title = "HTTP scenarios";
            w = 18;
            targets = [
              {
                expr = ''sum by (name) (increase(cs_bucket_overflowed_total{name=~"crowdsecurity/http-.*"}[$__range])) > 0'';
                legend = "{{name}}";
              }
            ];
          })
        ];
      }
      {
        title = "Security and edge services";
        h = 12;
        panels = [
          (lk.logs {
            title = "sshd, fail2ban, CrowdSec, Authelia, cloudflared";
            w = 24;
            expr = ''{hostname=~".+", unit=~"sshd.service|fail2ban.service|crowdsec.*|authelia-default.service|cloudflared-tunnel-.*"} |~ "(?i)''${search:regex}"'';
          })
        ];
      }
    ];
  };
in
{
  flake.meta.monitoring.dashboards.homelab-logs = logsExplorer;
}
