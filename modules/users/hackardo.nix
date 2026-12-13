{
  config,
  inputs,
  ...
}:
{
  flake.meta.users.hackardo = {
    email = config.flake.lib.fromBase64 "aGFja2FyZG9AZ21haWwuY29t";
    description = "Andrea Accardo";
    name = "hackardo";
    uid = 502;
  };

  flake.modules.darwin.hackardo =
    { pkgs, ... }:
    {
      nix.settings.allowed-users = [ config.flake.meta.users.hackardo.name ];

      users.users.${config.flake.meta.users.hackardo.name} = {
        inherit (config.flake.meta.users.hackardo)
          description
          name
          uid
          ;
        home = "/Users/${config.flake.meta.users.hackardo.name}";
        shell = pkgs.zsh;
      };

      system.defaults.dock.persistent-apps = [
        "/Applications/Safari.app"
        {
          spacer = {
            small = true;
          };
        }
        "/Users/${config.flake.meta.users.hackardo.name}/Applications/Proton\ Mail.app"
        "/Users/${config.flake.meta.users.hackardo.name}/Applications/Proton\ Calendar.app"
        {
          spacer = {
            small = true;
          };
        }
      ]
      ++ [
        "/Users/${config.flake.meta.users.hackardo.name}/Applications/Nix Apps/Spotify.app"
        {
          spacer = {
            small = true;
          };
        }
      ]
      ++ [
        "${pkgs.ghostty-bin}/Applications/Ghostty.app"
        {
          spacer = {
            small = true;
          };
        }
      ]
      ++ [
        "/System/Applications/System Settings.app"
        {
          spacer = {
            small = true;
          };
        }
      ];
    };

  flake.modules.homeManager.hackardo = {
    imports = with config.flake.modules.homeManager; [
      config.flake.modules.homeManager."1password"
      ai-models-lumo
      base
      dev-personal
      file-sync
      git
      github
      github-cli
      gitlab
      media
      nix-github-access-token
      shell
      sops
      sops-cli
      ssh
      ssh-mesh
      theme
    ];
    sops.defaultSopsFile = "${inputs.self}/secrets/users/hackardo.yaml";
    services.rclone.remotes = [
      "koofr"
      "gdrive"
      "proton-drive"
    ];
    home.username = config.flake.meta.users.hackardo.name;
    home.stateVersion = "24.11";
  };
}
