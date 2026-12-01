{ lib, ... }:
{
  # The user's podman API socket, for anything in that user's containers that
  # speaks the Docker API: the Beszel agent, the podman exporter and the
  # docker-socket-proxy. Each of them imports this module and enables it.
  flake.modules.homeManager.homelab-podman-socket =
    hmArgs@{ pkgs, ... }:
    let
      cfg = hmArgs.config.services.homelab-podman-socket;
    in
    {
      # Several modules of the same user import this one; the module system
      # drops the repeats because they share this key.
      key = "homelab-podman-socket";

      options.services.homelab-podman-socket.enable = lib.mkEnableOption "the podman API socket for this user's own podman";

      config = lib.mkIf cfg.enable {
        services.podman.enable = true;

        # Let home-manager itself reconcile *live* sessions gracefully.
        # sd-switch checks `systemctl --user is-system-running` before
        # touching anything, so it no-ops safely if the session isn't
        # reachable instead of throwing.
        systemd.user.startServices = "sd-switch";

        # Declare podman.socket ourselves instead of relying on
        # `systemctl --user enable` from an activation script. Writing
        # these files + the Install symlink is pure filesystem work done
        # by the HM build/activation — it needs no D-Bus/session at all.
        # Because the user has `linger = true`, systemd-logind starts
        # user@901.service at boot regardless of any login, and it will
        # pick these enabled units up on its own.
        systemd.user.sockets.podman = {
          Unit.Description = "Podman API Socket";
          Socket = {
            ListenStream = "%t/podman/podman.sock";
            SocketMode = "0660";
          };
          Install.WantedBy = [ "sockets.target" ];
        };

        systemd.user.services.podman = {
          Unit = {
            Description = "Podman API Service";
            Requires = [ "podman.socket" ];
            After = [ "podman.socket" ];
            StartLimitIntervalSec = 0;
          };
          Service = {
            Delegate = true;
            Type = "exec";
            KillMode = "process";
            ExecStart = "${pkgs.podman}/bin/podman system service";
          };
        };
      };
    };
}
