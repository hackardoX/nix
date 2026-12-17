{
  # Local clones the agents may consult as references. They are never cloned
  # or fetched. The Lima VM mounts only the current repository, so they resolve on the host only.
  flake.modules.homeManager.work.programs.opencode.settings.references = {
    nix = {
      path = "~/GitHub/nix";
      description = "Personal Nix flake: Home Manager, nix-darwin, OpenCode config.";
    };
    proton-clients = {
      path = "~/GitLab/proton/clients";
      description = "Proton web clients monorepo.";
    };
    proton-monorepo = {
      path = "~/GitLab/proton/monorepo";
      description = "Proton monorepo.";
    };
    proton-packages = {
      path = "~/GitLab/proton/packages";
      description = "Shared packages and libraries.";
    };
  };
}
