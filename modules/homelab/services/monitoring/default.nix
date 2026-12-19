{
  config,
  lib,
  ...
}:
let
  monitoringUid = 906;
  monitoringGid = 906;
  monitoringUser = "monitoring";
  monitoringGroup = "monitoring";
  monitoringAppDir = "/var/lib/podman/monitoring";

  ports = config.flake.meta.reverse-proxy.ports;
in
{
  # Every container uses pasta networking, like the Beszel hub: the stack talks
  # over host loopback. Published ports (`ports`) are the way in, and the
  # `-T` entries in `network` are the way out (container loopback -> host
  # loopback). A bridge network has no such way out, so it could not scrape
  # CrowdSec, which only listens on 127.0.0.1.
  flake.meta.monitoring = {
    user = monitoringUser;
    group = monitoringGroup;
    appDir = monitoringAppDir;
    alloyPort = 12345;
    crowdsecMetricsPort = 6060;
  };

  flake.lib.monitoring.loopback = port: "http://127.0.0.1:${toString port}";

  flake.modules.nixos.homelab-monitoring = {
    users.users.${monitoringUser} = {
      uid = monitoringUid;
      isSystemUser = true;
      group = monitoringGroup;
      extraGroups = [
        # Alloy reads the journal (see its GroupAdd).
        "systemd-journal"
        "homelab-users"
      ];
      createHome = true;
      home = "/var/lib/${monitoringUser}";
      autoSubUidGidRange = true;
      linger = true;
    };

    users.groups.${monitoringGroup} = {
      gid = monitoringGid;
    };

    systemd.tmpfiles.rules = [
      "d ${monitoringAppDir} 0750 ${monitoringUser} ${monitoringGroup} -"
      # Alloy bind mounts it, and journald only keeps a persistent journal
      # (Storage=auto) where this directory exists. Same mode as systemd's own
      # tmpfiles rule for it.
      "d /var/log/journal 2755 root systemd-journal -"
    ];

    boot.initrd.impermanence.persist.directories = [
      {
        directory = monitoringAppDir;
        user = monitoringUser;
        group = monitoringGroup;
        mode = "0750";
      }
    ];

    home-manager.users.${monitoringUser} = {
      home.username = monitoringUser;
      home.stateVersion = "26.05";
      imports = with config.flake.modules.homeManager; [
        base
        podman-secrets
        # The podman exporter reads this user's podman socket.
        homelab-podman-socket
        homelab-docker-socket-proxy
        homelab-beszel-agent
        homelab-monitoring
      ];
      services.homelab-docker-socket-proxy.port = ports.monitoring-docker-socket-proxy;
      services.homelab-beszel-agent.port = ports.beszel-agent-monitoring;
    };

    # Caddy's request log, as JSON on stdout: it lands in the journal, and from
    # there in Loki. The file logger in reverse-proxy feeds CrowdSec and is not
    # readable by Alloy (the monitoring user is not in the caddy group).
    services.caddy.globalConfig = lib.mkAfter ''
      log access-journal {
        include http.log.access
        output stdout
        format json
      }
    '';
  };

  flake.modules.homeManager.homelab-monitoring = {
    xdg.configFile."containers/storage.conf".text = ''
      [storage]
      graphroot = "${monitoringAppDir}/containers"
    '';

    services.podman.enable = true;
  };
}
