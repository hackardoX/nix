{ config, lib, ... }:
let
  dockerProxyImage = "ghcr.io/tecnativa/docker-socket-proxy:v0.4.2@sha256:1f3a6f303320723d199d2316a3e82b2e2685d86c275d5e3deeaf182573b47476";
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
        enable = lib.mkEnableOption "a read-only docker-socket-proxy for this user's own podman";
        port = lib.mkOption {
          type = lib.types.port;
          description = "Loopback port to publish the proxy on. Must be unique per user on this host.";
        };
      };

      config = lib.mkIf cfg.enable {
        services.homelab-podman-socket.enable = true;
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
