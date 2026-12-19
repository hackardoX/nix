{
  flake.meta.monitoring.alertRules = {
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
        name = "host";
        rules = [
          {
            alert = "HostDiskAlmostFull";
            expr = ''100 * (1 - max by (device) (node_filesystem_avail_bytes{job="node",fstype=~"btrfs|ext4|xfs"}) / max by (device) (node_filesystem_size_bytes{job="node",fstype=~"btrfs|ext4|xfs"})) > 90'';
            for = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "Disk {{ $labels.device }} is almost full";
              description = "Usage is above 90% for 10 minutes";
            };
          }
          {
            alert = "HostHighMemoryUsage";
            expr = ''100 * (1 - node_memory_MemAvailable_bytes{job="node"} / node_memory_MemTotal_bytes{job="node"}) > 90'';
            for = "10m";
            labels.severity = "critical";
            annotations = {
              summary = "Host memory usage is high";
              description = "Memory in use is above 90% for 10 minutes";
            };
          }
          {
            alert = "SystemdUnitFailed";
            expr = ''node_systemd_unit_state{job="node",state="failed"} == 1'';
            for = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "systemd unit {{ $labels.name }} failed";
              description = "The unit has been in the failed state for 5 minutes";
            };
          }
        ];
      }
      {
        name = "security";
        rules = [
          {
            alert = "SSHBruteForce";
            expr = ''sum(increase(cs_bucket_overflowed_total{name=~".*ssh.*"}[15m])) > 0'';
            labels.severity = "warning";
            annotations = {
              summary = "CrowdSec detected SSH brute force";
              description = "An SSH scenario overflowed in the last 15 minutes";
            };
          }
        ];
      }
      {
        name = "logging";
        rules = [
          {
            alert = "LogShipperSilent";
            expr = "sum(rate(loki_write_sent_entries_total[15m])) == 0";
            for = "5m";
            labels.severity = "critical";
            annotations = {
              summary = "Alloy sent no logs to Loki";
              description = "No log entries were shipped for 20 minutes";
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
}
