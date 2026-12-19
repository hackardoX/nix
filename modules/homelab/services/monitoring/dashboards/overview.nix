{ config, ... }:
let
  inherit (config.flake.lib.grafana)
    dashboard
    dsVariable
    warnCrit
    okUntilOne
    prom
    lk
    ;

  # The node exporter job (see prometheusConfig in default.nix).
  node = ''job="node"'';
  disks = ''fstype=~"btrfs|ext4|xfs"'';

  # Every journal entry has a hostname, which makes it a valid stream anchor:
  # a selector needs one matcher that does not match the empty string.
  allLogs = ''{hostname=~".+"}'';
  errorLevel = ''detected_level=~"error|critical|fatal"'';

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
in
{
  flake.meta.monitoring.dashboards.homelab-overview = overview;
}
