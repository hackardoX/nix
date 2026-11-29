{
  inputs,
  lib,
  ...
}:
let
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
  flake.modules.darwin.rclone = polyModule;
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
