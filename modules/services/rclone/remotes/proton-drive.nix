{
  config,
  inputs,
  lib,
  ...
}:
let
  # `rclone config update` (what Home Manager runs) obscures a password only when the value does
  # not already look obscured. A plain TOTP seed (base32) can pass as base64, so rclone may keep
  # it as is and later reveal it into garbage. Store the output of `rclone obscure -` for
  # `password` and `otp-secret-key` in the secrets file; `username` stays plain.
  polyModule = {
    sops.secrets = {
      "rclone/proton-drive/username" = {
        sopsFile = "${inputs.self}/secrets/shared/secrets.yaml";
      };
      "rclone/proton-drive/password" = {
        sopsFile = "${inputs.self}/secrets/shared/secrets.yaml";
      };
      "rclone/proton-drive/otp-secret-key" = {
        sopsFile = "${inputs.self}/secrets/shared/secrets.yaml";
      };
    };
  };
in
{
  flake.modules.nixos.rclone = polyModule;
  # sops-nix makes the secrets root-owned with mode 0400, which the user's Home Manager
  # rclone-config service cannot read. Darwin only: the HomeLab has no such user, and sops-nix
  # fails there when the owner does not exist.
  flake.modules.darwin.rclone = {
    imports = [ polyModule ];
    sops.secrets =
      lib.genAttrs
        [
          "rclone/proton-drive/username"
          "rclone/proton-drive/password"
          "rclone/proton-drive/otp-secret-key"
        ]
        (_: {
          owner = config.flake.meta.users.hackardo.name;
        });
  };
  flake.modules.homeManager.rclone = hmArgs: {
    programs.rclone.remotes =
      lib.mkIf (builtins.elem "proton-drive" hmArgs.config.services.rclone.remotes)
        {
          proton-drive = {
            config = {
              type = "protondrive";
            };

            secrets = {
              username = hmArgs.osConfig.sops.secrets."rclone/proton-drive/username".path;
              password = hmArgs.osConfig.sops.secrets."rclone/proton-drive/password".path;
              otp_secret_key = hmArgs.osConfig.sops.secrets."rclone/proton-drive/otp-secret-key".path;
            };
          };
        };
  };
}
