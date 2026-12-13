{ config, lib, ... }:
let
  dockerProxyImage = "ghcr.io/tecnativa/docker-socket-proxy:v0.5.0@sha256:1f5038b54f06c3e18422902cf00ba21803d1c97805aae032e5e6673d532d3459";
in
{
  flake.modules.homeManager.homelab-docker-socket-proxy =
    hmArgs@{ osConfig, ... }:
    let
      cfg = hmArgs.config.services.homelab-docker-socket-proxy;
    in
    {
      imports = [ config.flake.modules.homeManager.homelab-podman-socket ];

      options.services.homelab-docker-socket-proxy = {
        port = lib.mkOption {
          type = lib.types.port;
          description = "Loopback port to publish the proxy on. Must be unique per user on this host.";
        };
      };

      config = {
        services.podman.enable = true;
        services.podman.containers.dockerproxy = {
          image = dockerProxyImage;
          autoStart = true;
          userNS = "keep-id:uid=0,gid=0";
          environment = {
            TZ = osConfig.time.timeZone;
            CONTAINERS = "1";
            POST = "0";
            SOCKET_PATH = "/run/podman/podman.sock";
          };
          volumes = [
            "%t/podman/podman.sock:/run/podman/podman.sock:ro"
          ];
          ports = [ "127.0.0.1:${toString cfg.port}:2375" ];
          extraConfig = {
            Container.Memory = "64m";
            Container.NoNewPrivileges = true;
            # Make the container's generated quadlet unit wait for the
            # socket to actually be listening before it tries to bind-mount it.
            Unit = {
              Requires = [ "podman.socket" ];
              After = [ "podman.socket" ];
            };
          };
        };
      };
    };
}
