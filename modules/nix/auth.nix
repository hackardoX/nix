{ inputs, ... }:
{
  flake.modules.homeManager.nix-github-access-token = hmArgs: {
    sops.secrets."nix/github-access-token".sopsFile = "${inputs.self}/secrets/shared/secrets.yaml";
    sops.templates."nix-github-access-token".content = ''
      access-tokens = github.com=${hmArgs.config.sops.placeholder."nix/github-access-token"}
    '';
    nix.extraOptions = ''
      !include ${hmArgs.config.sops.templates."nix-github-access-token".path}
    '';
  };
}
