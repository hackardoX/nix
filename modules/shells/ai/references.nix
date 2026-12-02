{
  # Local clones the agents may consult as references. They are never cloned
  # or fetched. The sandbox reads them through its trusted roots (sandbox/default.nix),
  # so they need no grant of their own.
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
