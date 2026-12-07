{
  config,
  inputs,
  lib,
  ...
}:
let
  email = config.flake.meta.users.hackardo.email;
  polyModule = {
    sops.secrets."rclone/koofr/password" = {
      sopsFile = "${inputs.self}/secrets/shared/secrets.yaml";
    };
  };
in
{
  flake.modules.nixos.rclone = polyModule;
  # sops-nix makes the secret root-owned with mode 0400, which the user's Home Manager
  # rclone-config service cannot read. Darwin only: the HomeLab has no such user, and sops-nix
  # fails there when the owner does not exist.
  flake.modules.darwin.rclone = {
    imports = [ polyModule ];
    sops.secrets."rclone/koofr/password".owner = config.flake.meta.users.hackardo.name;
  };
  flake.modules.homeManager.rclone = hmArgs: {
    programs.rclone.remotes = lib.mkIf (builtins.elem "koofr" hmArgs.config.services.rclone.remotes) {
      koofr = {
        config = {
          type = "koofr";
          endpoint = "https://app.koofr.net";
          user = email;
        };

        secrets = {
          password = hmArgs.osConfig.sops.secrets."rclone/koofr/password".path;
        };
      };
    };
  };
}
