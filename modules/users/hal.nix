{ config, inputs, ... }:
{
  flake.meta.users.hal = {
    email = config.flake.meta.users.hackardo.email;
    description = "HAL 9000";
    name = "hal";
    uid = 9000;
  };

  flake.modules.nixos.hal =
    nixosArgs@{ pkgs, ... }:
    {
      sops.secrets."hal/hashed_password" = {
        sopsFile = "${inputs.self}/secrets/users/hal.yaml";
        neededForUsers = true;
      };
      sops.secrets."hal/authorized_key" = {
        sopsFile = "${inputs.self}/secrets/shared/ssh.yaml";
        key = "ssh/hal.pub";
        owner = config.flake.meta.users.hal.name;
        group = config.flake.meta.users.hal.name;
      };
      sops.secrets."hal/sudo_authorized_key" = {
        sopsFile = "${inputs.self}/secrets/users/hal.yaml";
        path = "/etc/ssh/hal/authorized_sudo_keys";
        owner = config.flake.meta.users.hal.name;
        group = config.flake.meta.users.hal.name;
      };

      nix.settings.allowed-users = [ config.flake.meta.users.hal.name ];

      users.users.${config.flake.meta.users.hal.name} = {
        inherit (config.flake.meta.users.hal) description uid;
        isNormalUser = true;
        group = config.flake.meta.users.hal.primaryGroup;
        shell = pkgs.zsh;
        hashedPasswordFile = nixosArgs.config.sops.secrets."hal/hashed_password".path;
        extraGroups = [ "wheel" ];
      };

      users.groups.${config.flake.meta.users.hal.primaryGroup} = {
        gid = config.flake.meta.users.hal.uid;
      };
    };

  flake.modules.homeManager.hal = {
    imports = with config.flake.modules.homeManager; [
      base
      git
      github
      nix-github-access-token
      sops
      ssh
    ];
    sops.defaultSopsFile = "${inputs.self}/secrets/users/hal.yaml";
    home.username = config.flake.meta.users.hal.name;
    home.stateVersion = "26.05";
  };
}
