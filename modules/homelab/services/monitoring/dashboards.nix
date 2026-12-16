{ lib, ... }:
let
  # Grafana dashboards as data. default.nix mounts them into Grafana (file
  # provisioning) and check.nix validates every query in them.
  #
  # Panels point at a datasource variable (hidden, see dsVariable) instead of
  # a fixed uid: the provisioned datasources get a generated uid, and changing
  # it on a Grafana that already stored them makes provisioning fail.

  prometheus = {
    type = "prometheus";
    uid = "\${ds_prometheus}";
  };
  loki = {
    type = "loki";
    uid = "\${ds_loki}";
  };

  dsVariable = name: label: type: {
    inherit name label type;
    query = type;
    hide = 2;
    refresh = 1;
    current = { };
    options = [ ];
  };

  # A Loki label_values() variable. "All" is `.*`, not `.+`: a stream has a
  # `container` or a `unit`, never both, so each selector has to accept the
  # other one being empty.
  lokiLabelVariable = name: label: {
    inherit name label;
    type = "query";
    datasource = loki;
    query = {
      inherit label;
      refId = "LokiVariableQueryEditor-VariableQuery";
      stream = "";
      type = 1;
    };
    refresh = 2;
    sort = 1;
    multi = true;
    includeAll = true;
    allValue = ".*";
    current = {
      selected = true;
      text = [ "All" ];
      value = [ "$__all" ];
    };
  };

  # --- targets and thresholds ------------------------------------------------

  refIds = [
    "A"
    "B"
    "C"
    "D"
    "E"
    "F"
  ];

  mkTargets =
    ds: extra: targets:
    lib.imap0 (
      i: t:
      {
        datasource = ds;
        inherit (t) expr;
        legendFormat = t.legend or "";
        refId = builtins.elemAt refIds i;
      }
      // extra
    ) targets;

  green = {
    color = "green";
    value = null;
  };
  above = color: value: { inherit color value; };

  # Green, then orange at `warn`, then red at `crit`.
  warnCrit = warn: crit: [
    green
    (above "orange" warn)
    (above "red" crit)
  ];
  # Green until the value reaches 1.
  okUntilOne = [
    green
    (above "red" 1)
  ];
  noThresholds = [ green ];

  thresholds = steps: {
    mode = "absolute";
    inherit steps;
  };

  # --- panels ----------------------------------------------------------------
  # Each constructor takes the datasource first. `w` is the width in grid
  # columns (24 per row); `layout` turns it into a gridPos.

  reduceOptions = {
    calcs = [ "lastNotNull" ];
    fields = "";
    values = false;
  };

  stat =
    ds:
    {
      title,
      expr,
      w,
      unit ? "none",
      steps ? noThresholds,
      description ? "",
      extra ? { },
    }:
    {
      type = "stat";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds extra [ { inherit expr; } ];
      fieldConfig = {
        defaults = {
          inherit unit;
          thresholds = thresholds steps;
          color.mode = "thresholds";
        };
        overrides = [ ];
      };
      options = {
        inherit reduceOptions;
        colorMode = "value";
        graphMode = "area";
        justifyMode = "auto";
        orientation = "auto";
        textMode = "auto";
      };
    };

  timeseries =
    ds:
    {
      title,
      targets,
      w,
      unit ? "none",
      stack ? false,
      bars ? false,
      max ? null,
      description ? "",
      extra ? { },
    }:
    {
      type = "timeseries";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds extra targets;
      fieldConfig = {
        defaults = {
          inherit unit max;
          min = 0;
          color.mode = "palette-classic";
          custom = {
            drawStyle = if bars then "bars" else "line";
            lineWidth = 1;
            fillOpacity =
              if bars then
                80
              else if stack then
                30
              else
                10;
            showPoints = "never";
            spanNulls = false;
            stacking = {
              mode = if stack || bars then "normal" else "none";
              group = "A";
            };
          };
        };
        overrides = [ ];
      };
      options = {
        legend = {
          displayMode = "list";
          placement = "bottom";
          showLegend = true;
          calcs = [ ];
        };
        tooltip = {
          mode = "multi";
          sort = "desc";
        };
      };
    };

  # One bar per series, from an instant query (or the last point of a range).
  bargauge =
    ds:
    {
      title,
      targets,
      w,
      unit ? "none",
      max ? null,
      steps ? noThresholds,
      description ? "",
      extra ? { },
    }:
    {
      type = "bargauge";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds extra targets;
      fieldConfig = {
        defaults = {
          inherit unit max;
          min = 0;
          thresholds = thresholds steps;
          color.mode = "thresholds";
        };
        overrides = [ ];
      };
      options = {
        inherit reduceOptions;
        orientation = "horizontal";
        displayMode = "gradient";
        showUnfilled = true;
        valueMode = "color";
      };
    };

  logs =
    ds:
    {
      title,
      expr,
      w,
      description ? "",
    }:
    {
      type = "logs";
      inherit title description w;
      datasource = ds;
      targets = mkTargets ds {
        queryType = "range";
        maxLines = 500;
      } [ { inherit expr; } ];
      options = {
        showTime = true;
        showLabels = false;
        showCommonLabels = false;
        wrapLogMessage = true;
        prettifyLogMessage = false;
        enableLogDetails = true;
        dedupStrategy = "none";
        sortOrder = "Descending";
      };
    };

  # --- layout ----------------------------------------------------------------

  # rows: list of { title?, h?, panels }. A row with a title gets a header.
  # The panels of a row sit side by side, left to right, `h` grid units tall.
  layout =
    rows:
    let
      place =
        acc: r:
        let
          h = r.h or 8;
          header = lib.optional (r ? title) {
            type = "row";
            inherit (r) title;
            collapsed = false;
            panels = [ ];
            gridPos = {
              h = 1;
              w = 24;
              x = 0;
              inherit (acc) y;
            };
          };
          y0 = acc.y + builtins.length header;
          placed =
            (builtins.foldl'
              (a: p: {
                x = a.x + p.w;
                out = a.out ++ [
                  (
                    removeAttrs p [ "w" ]
                    // {
                      gridPos = {
                        inherit h;
                        inherit (p) w;
                        inherit (a) x;
                        y = y0;
                      };
                    }
                  )
                ];
              })
              {
                x = 0;
                out = [ ];
              }
              r.panels
            ).out;
        in
        {
          y = y0 + h;
          out = acc.out ++ header ++ placed;
        };
    in
    lib.imap1 (i: p: p // { id = i; })
      (builtins.foldl' place {
        y = 0;
        out = [ ];
      } rows).out;

  dashboard =
    {
      uid,
      title,
      variables,
      rows,
      tags ? [ ],
      from ? "now-6h",
    }:
    {
      inherit uid title;
      tags = [ "homelab" ] ++ tags;
      schemaVersion = 39;
      version = 1;
      editable = true;
      graphTooltip = 1;
      timezone = "browser";
      refresh = "1m";
      time = {
        inherit from;
        to = "now";
      };
      templating.list = variables;
      annotations.list = [ ];
      panels = layout rows;
    };

  # --- queries ---------------------------------------------------------------

  # The node exporter job (see prometheusConfig in default.nix).
  node = ''job="node"'';
  disks = ''fstype=~"btrfs|ext4|xfs"'';

  # Every journal entry has a hostname, which makes it a valid stream anchor:
  # a selector needs one matcher that does not match the empty string.
  allLogs = ''{hostname=~".+"}'';
  errorLevel = ''detected_level=~"error|critical|fatal"'';
  caddyAccess = ''{hostname=~".+", unit="caddy.service"} |= "http.log.access"'';

  prom = {
    stat = stat prometheus;
    timeseries = timeseries prometheus;
    bargauge = bargauge prometheus;
  };
  lk = {
    stat = stat loki;
    timeseries = timeseries loki;
    bargauge = bargauge loki;
    logs = logs loki;
  };

  # --- overview --------------------------------------------------------------

  overview = dashboard {
    uid = "homelab-overview";
    title = "Homelab Overview";
    tags = [ "overview" ];
    variables = [
      (dsVariable "ds_prometheus" "Prometheus" "prometheus")
      (dsVariable "ds_loki" "Loki" "loki")
    ];
    rows = [
      {
        title = "Host";
        h = 4;
        panels = [
          (prom.stat {
            title = "Uptime";
            w = 4;
            unit = "s";
            expr = "time() - node_boot_time_seconds{${node}}";
          })
          (prom.stat {
            title = "CPU";
            w = 4;
            unit = "percent";
            steps = warnCrit 70 90;
            expr = ''100 * (1 - avg(rate(node_cpu_seconds_total{${node},mode="idle"}[$__rate_interval])))'';
          })
          (prom.stat {
            title = "Memory";
            w = 4;
            unit = "percent";
            steps = warnCrit 75 90;
            expr = "100 * (1 - node_memory_MemAvailable_bytes{${node}} / node_memory_MemTotal_bytes{${node}})";
          })
          (prom.stat {
            title = "Fullest disk";
            w = 4;
            unit = "percent";
            steps = warnCrit 75 90;
            expr = "100 * max(1 - node_filesystem_avail_bytes{${node},${disks}} / node_filesystem_size_bytes{${node},${disks}})";
          })
          (prom.stat {
            title = "Failed units";
            w = 4;
            steps = okUntilOne;
            description = "systemd units in the failed state (node exporter systemd collector).";
            expr = ''count(node_systemd_unit_state{${node},state="failed"} == 1) or vector(0)'';
          })
          (prom.stat {
            title = "Scrape targets down";
            w = 4;
            steps = okUntilOne;
            expr = "count(up == 0) or vector(0)";
          })
        ];
      }
      {
        h = 8;
        panels = [
          (prom.timeseries {
            title = "CPU by mode";
            w = 12;
            unit = "percent";
            max = 100;
            stack = true;
            targets = [
              {
                expr = ''100 * sum by (mode) (rate(node_cpu_seconds_total{${node},mode!="idle"}[$__rate_interval])) / scalar(count(node_cpu_seconds_total{${node},mode="idle"}))'';
                legend = "{{mode}}";
              }
            ];
          })
          (prom.timeseries {
            title = "Memory";
            w = 12;
            unit = "bytes";
            targets = [
              {
                expr = "node_memory_MemTotal_bytes{${node}} - node_memory_MemAvailable_bytes{${node}}";
                legend = "used";
              }
              {
                expr = "node_memory_Cached_bytes{${node}}";
                legend = "page cache";
              }
              {
                expr = "node_memory_MemTotal_bytes{${node}}";
                legend = "total";
              }
            ];
          })
        ];
      }
      {
        h = 8;
        panels = [
          (prom.timeseries {
            title = "Network";
            w = 12;
            unit = "Bps";
            targets = [
              {
                expr = ''sum by (device) (rate(node_network_receive_bytes_total{${node},device!~"lo|veth.*|podman.*|tap.*"}[$__rate_interval]))'';
                legend = "{{device}} in";
              }
              {
                expr = ''sum by (device) (rate(node_network_transmit_bytes_total{${node},device!~"lo|veth.*|podman.*|tap.*"}[$__rate_interval]))'';
                legend = "{{device}} out";
              }
            ];
          })
          (prom.timeseries {
            title = "Disk I/O";
            w = 12;
            unit = "Bps";
            description = "Whole disks only: partitions and device-mapper (LUKS) devices sit on top of them, so counting those too would count the traffic twice.";
            targets = [
              {
                expr = ''sum by (device) (rate(node_disk_read_bytes_total{${node},device=~"nvme[0-9]+n[0-9]+|sd[a-z]+|vd[a-z]+|mmcblk[0-9]+"}[$__rate_interval]))'';
                legend = "{{device}} read";
              }
              {
                expr = ''sum by (device) (rate(node_disk_written_bytes_total{${node},device=~"nvme[0-9]+n[0-9]+|sd[a-z]+|vd[a-z]+|mmcblk[0-9]+"}[$__rate_interval]))'';
                legend = "{{device}} write";
              }
            ];
          })
        ];
      }
      {
        h = 7;
        panels = [
          (prom.bargauge {
            title = "Filesystem usage";
            w = 12;
            unit = "percent";
            max = 100;
            steps = warnCrit 75 90;
            description = "One bar per device: the btrfs subvolumes (/, /persist, /nix, ...) share one device and one capacity.";
            targets = [
              {
                expr = "100 * (1 - max by (device) (node_filesystem_avail_bytes{${node},${disks}}) / max by (device) (node_filesystem_size_bytes{${node},${disks}}))";
                legend = "{{device}}";
              }
            ];
          })
          (prom.timeseries {
            title = "Load average";
            w = 12;
            targets = [
              {
                expr = "node_load1{${node}}";
                legend = "1m";
              }
              {
                expr = "node_load5{${node}}";
                legend = "5m";
              }
              {
                expr = "node_load15{${node}}";
                legend = "15m";
              }
            ];
          })
        ];
      }
      {
        title = "Containers (monitoring stack)";
        h = 4;
        panels = [
          (prom.stat {
            title = "Running";
            w = 6;
            description = "Only the monitoring user's containers: the podman exporter reads that one user's podman socket.";
            expr = "count(podman_container_state == 2) or vector(0)";
          })
          (prom.stat {
            title = "Not running";
            w = 6;
            steps = okUntilOne;
            expr = "count(podman_container_state != 2) or vector(0)";
          })
          (prom.stat {
            title = "CPU";
            w = 6;
            unit = "percentunit";
            description = "Sum over the containers, 100% is one core.";
            expr = "sum(rate(podman_container_cpu_seconds_total[$__rate_interval]))";
          })
          (prom.stat {
            title = "Memory";
            w = 6;
            unit = "bytes";
            expr = "sum(podman_container_mem_usage_bytes)";
          })
        ];
      }
      {
        h = 8;
        panels = [
          (prom.timeseries {
            title = "Container CPU";
            w = 12;
            unit = "percentunit";
            targets = [
              {
                expr = "rate(podman_container_cpu_seconds_total[$__rate_interval]) * on(id) group_left(name) podman_container_info";
                legend = "{{name}}";
              }
            ];
          })
          (prom.timeseries {
            title = "Container memory";
            w = 12;
            unit = "bytes";
            targets = [
              {
                expr = "podman_container_mem_usage_bytes * on(id) group_left(name) podman_container_info";
                legend = "{{name}}";
              }
            ];
          })
        ];
      }
      {
        title = "Security (CrowdSec)";
        h = 4;
        panels = [
          (prom.stat {
            title = "Active decisions";
            w = 6;
            description = "Bans and captchas in force, including the community blocklist.";
            expr = "sum(cs_active_decisions) or vector(0)";
          })
          (prom.stat {
            title = "Scenario overflows (24h)";
            w = 6;
            description = "Local detections: a scenario's bucket overflowed.";
            expr = "sum(increase(cs_bucket_overflowed_total[24h])) or vector(0)";
          })
          (prom.stat {
            title = "WAF requests (24h)";
            w = 6;
            description = "Requests inspected by the CrowdSec AppSec engine. Zero until the WAF is deployed.";
            expr = "sum(increase(cs_appsec_reqs_total[24h])) or vector(0)";
          })
          (prom.stat {
            title = "WAF blocks (24h)";
            w = 6;
            description = "Requests the AppSec engine asked Caddy to block.";
            expr = "sum(increase(cs_appsec_block_total[24h])) or vector(0)";
          })
        ];
      }
      {
        h = 8;
        panels = [
          (prom.timeseries {
            title = "Active decisions by origin";
            w = 12;
            targets = [
              {
                expr = "sum by (origin) (cs_active_decisions)";
                legend = "{{origin}}";
              }
            ];
          })
          (prom.timeseries {
            title = "Scenario overflows";
            w = 12;
            bars = true;
            targets = [
              {
                expr = "sum by (name) (increase(cs_bucket_overflowed_total[$__rate_interval]))";
                legend = "{{name}}";
              }
            ];
          })
        ];
      }
      {
        title = "Logs";
        h = 8;
        panels = [
          (lk.timeseries {
            title = "Log volume";
            w = 12;
            bars = true;
            description = "Lines per interval, by container or systemd unit.";
            extra.queryType = "range";
            targets = [
              {
                expr = "sum by (container, unit) (count_over_time(${allLogs}[$__auto]))";
                legend = "{{container}}{{unit}}";
              }
            ];
          })
          (lk.timeseries {
            title = "Errors";
            w = 12;
            bars = true;
            description = "Lines Loki detected as error, critical or fatal (detected_level).";
            extra.queryType = "range";
            targets = [
              {
                expr = "sum by (container, unit) (count_over_time(${allLogs} | ${errorLevel} [$__auto]))";
                legend = "{{container}}{{unit}}";
              }
            ];
          })
        ];
      }
      {
        h = 10;
        panels = [
          (lk.logs {
            title = "Recent errors";
            w = 24;
            expr = "${allLogs} | ${errorLevel}";
          })
        ];
      }
    ];
  };

  # --- logs explorer ---------------------------------------------------------

  # The container/unit/search/level selection shared by the explorer panels.
  selected = ''{hostname=~".+", container=~"$container", unit=~"$unit"} |~ "(?i)''${search:regex}" | detected_level=~"$level"'';

  logsExplorer = dashboard {
    uid = "homelab-logs";
    title = "Logs Explorer";
    tags = [ "logs" ];
    from = "now-1h";
    variables = [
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
  flake.lib.monitoring.dashboards = {
    homelab-overview = overview;
    homelab-logs = logsExplorer;
  };
}
