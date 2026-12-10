{ config, inputs, ... }:
{
  configurations.darwin.Andrea-MacBook-Air.module = {
    sops.defaultSopsFile = "${inputs.self}/secrets/hosts/Andrea-MacBook-Air/secrets.yaml";
    sops.secrets = {
      "ssh/andrea_mac_book_air.pub" = {
        sopsFile = "${inputs.self}/secrets/shared/ssh.yaml";
        path = "/Users/${config.flake.meta.users.hackardo.name}/.ssh/andrea_mac_book_air.pub";
        owner = config.flake.meta.users.hackardo.name;
        group = "staff";
        mode = "0644";
      };
      "ssh/hal.pub" = {
        sopsFile = "${inputs.self}/secrets/shared/ssh.yaml";
        path = "/Users/${config.flake.meta.users.hackardo.name}/.ssh/hal.pub";
        owner = config.flake.meta.users.hackardo.name;
        group = "staff";
        mode = "0644";
      };
      "ssh/deploy.pub" = {
        sopsFile = "${inputs.self}/secrets/shared/ssh.yaml";
        path = "/Users/${config.flake.meta.users.hackardo.name}/.ssh/deploy.pub";
        owner = config.flake.meta.users.hackardo.name;
        group = "staff";
        mode = "0644";
      };
      "ssh/homelab_initrd.pub" = {
        sopsFile = "${inputs.self}/secrets/shared/ssh.yaml";
        path = "/Users/${config.flake.meta.users.hackardo.name}/.ssh/homelab_initrd.pub";
        owner = config.flake.meta.users.hackardo.name;
        group = "staff";
        mode = "0644";
      };
    };
  };
}
