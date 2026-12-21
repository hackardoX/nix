{ config, ... }:
let
  inherit (config.flake.meta.monitoring)
    appDir
    alloyPort
    user
    group
    ;
  inherit (config.flake.lib.monitoring) loopback;
  lokiPort = config.flake.meta.reverse-proxy.ports.loki;

  geoipDbPath = "/usr/share/geoip/country.mmdb";

  # The whole journal goes to Loki. Container logs reach it through podman's
  # journald log driver, which tags each entry with CONTAINER_NAME; everything
  # else (Caddy, Authelia, CrowdSec, sshd, the kernel, ...) comes from the
  # host's own units.
  alloyConfig = ''
    logging {
      level  = "info"
      format = "logfmt"
    }

    loki.relabel "journal" {
      forward_to = []

      rule {
        source_labels = ["__journal_container_name"]
        target_label  = "container"
      }

      // A container entry has no `unit`: its _SYSTEMD_UNIT is its user's
      // manager (user@<uid>.service), which says nothing about the container.
      rule {
        source_labels = ["__journal_container_name", "__journal__systemd_unit"]
        regex         = ";(.+)"
        target_label  = "unit"
        replacement   = "$1"
      }

      // Entries that belong to no unit at all (the kernel) fall back to their
      // syslog identifier.
      rule {
        source_labels = ["__journal_container_name", "__journal__systemd_unit", "__journal_syslog_identifier"]
        regex         = ";;(.+)"
        target_label  = "unit"
        replacement   = "$1"
      }

      // A login session gets a unit of its own. One stream per session would
      // grow the label set without bound.
      rule {
        source_labels = ["unit"]
        regex         = "session-[0-9]+\\.scope"
        target_label  = "unit"
        replacement   = "session.scope"
      }

      rule {
        source_labels = ["__journal__hostname"]
        target_label  = "hostname"
      }

      // Each service user runs its own podman: the Dawarich and Homepage users both run
      // homelab-beszel-agent, so the container name alone does not tell their logs apart.
      rule {
        source_labels = ["__journal_container_name", "__journal__uid"]
        regex         = ".+;(.+)"
        target_label  = "service_uid"
        replacement   = "$1"
      }
    }

    loki.source.journal "journal" {
      forward_to    = [loki.process.journal.receiver]
      relabel_rules = loki.relabel.journal.rules
      path          = "/var/log/journal"
    }

    // The client's country is structured metadata, not a label (it would
    // multiply the streams).
    loki.process "journal" {
      forward_to = [loki.write.default.receiver]

      stage.match {
        selector = `{container=~".+"}`

        stage.multiline {
          firstline     = `^(\d{4}-\d{2}-\d{2}|\[|\{|::|\d{1,3}\.\d{1,3}\.|(TRACE|DEBUG|INFO|WARN(ING)?|ERROR|FATAL|CRITICAL|PANIC)\b)`
          max_lines     = 200
          max_wait_time = "3s"
        }
      }

      stage.match {
        selector = `{unit="caddy.service"} |= "http.log.access"`

        stage.json {
          expressions = { client_ip = "request.client_ip" }
        }

        stage.geoip {
          source  = "client_ip"
          db      = "${geoipDbPath}"
          db_type = "country"
        }

        stage.structured_metadata {
          values = {
            geoip_country_name = "geoip_country_name",
            geoip_country_code = "geoip_country_code",
          }
        }
      }
    }

    loki.write "default" {
      endpoint {
        url = "${loopback lokiPort}/loki/api/v1/push"
      }
    }
  '';
in
{
  flake.meta.monitoring = { inherit alloyConfig geoipDbPath; };

  flake.modules.homeManager.homelab-monitoring =
    { osConfig, pkgs, ... }:
    let
      alloyConfigFile = pkgs.writeText "config.alloy" alloyConfig;
    in
    {
      systemd.user.tmpfiles.rules = [
        "d ${appDir}/alloy 0750 ${user} ${group} -"
        "d ${appDir}/alloy/data 0750 ${user} ${group} -"
      ];

      services.podman.containers.alloy = {
        image = "docker.io/grafana/alloy:v1.23.0";
        autoStart = true;
        userNS = "keep-id:uid=0,gid=0";
        network = [ "pasta:-T,${toString lokiPort}" ];
        ports = [ "127.0.0.1:${toString alloyPort}:${toString alloyPort}" ];

        environment.TZ = osConfig.time.timeZone;

        volumes = [
          "${pkgs.dbip-country-lite}/share/dbip/dbip-country-lite.mmdb:${geoipDbPath}:ro"
          "${appDir}/alloy/data:/var/lib/alloy"
          "${alloyConfigFile}:/etc/alloy/config.alloy:ro"
          "/var/log/journal:/var/log/journal:ro"
          "/etc/machine-id:/etc/machine-id:ro"
        ];

        exec = "run --server.http.listen-addr=0.0.0.0:${toString alloyPort} --storage.path=/var/lib/alloy/data /etc/alloy/config.alloy";

        extraConfig = {
          Unit = {
            After = [ "systemd-tmpfiles-setup.service" ];
            Wants = [ "systemd-tmpfiles-setup.service" ];
          };
          Container = {
            LogDriver = "journald";
            # Rootless containers drop the user's supplementary groups. The
            # journal is only readable by systemd-journal.
            GroupAdd = "keep-groups";
            NoNewPrivileges = true;
          };
        };
      };
    };
}
