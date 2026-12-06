{ config, ... }:
{
  configurations.darwin.Proton-MacBook-Pro.module = {
    imports = with config.flake.modules.darwin; [
      aaccardo
      base
      macos
      nix-workstation
      proton-pass
      sops
      sudo
      web-browsers
    ];

    home-manager.users.${config.flake.meta.users.aaccardo.name} =
      config.flake.modules.homeManager.aaccardo;
  };

  configurations.darwin.Proton-MacBook-Pro-CI.module = {
    imports = [ config.configurations.darwin.Proton-MacBook-Pro.module ];
    linux-builder.enable = false;
    # The CI runner has no SSH key for the private monorepo-ai-plugins GitLab repo, so the module
    # is dropped from the aaccardo home-manager config; everything else stays identical.
    home-manager.users.${config.flake.meta.users.aaccardo.name}.monorepo-ai-plugins.enable = false;
  };
}
