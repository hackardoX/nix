{ config, ... }:
let
  # Private GitLab repo, fetched over SSH with the key of whoever evaluates. Lazy: only forced
  # when a user imports the module below with `monorepo-ai-plugins.enable` left on (the default);
  # the CI runner has no key for it, so Proton-MacBook-Pro-CI disables the module.
  # To update, replace `rev` with the head of `main` (`git ls-remote <url> main`).
  src = fetchGit {
    url = config.flake.lib.fromBase64 "c3NoOi8vZ2l0QGdpdGxhYi5wcm90b250ZWNoLmNoL3Byb3Rvbi9jbGllbnRzL21vbm9yZXBvLWFpLXBsdWdpbnMuZ2l0";
    ref = "main";
    rev = "189341e7c50eeaaa1fc3918298ca72fc3592da0c";
  };

  readJSON = file: builtins.fromJSON (builtins.readFile "${src}/${file}");

  # The OpenCode profile the repo generates: skill dirs and rule globs of the portable plugins.
  profile = readJSON "opencode/opencode.json";
  expand = builtins.replaceStrings [ "{env:PROTON_CLIENTS_AI_PLUGINS}" ] [ "${src}" ];
  # The profile uses the V1 shape (`skills.paths`); V2 takes a plain list.
  skills = if builtins.isList (profile.skills or [ ]) then profile.skills else profile.skills.paths;

  marketplace = readJSON ".claude-plugin/marketplace.json";
in
{
  flake.modules.homeManager.monorepo-ai-plugins =
    hmArgs@{ lib, ... }:
    let
      claudeCode = hmArgs.config.programs.claude-code;

      # One entry per skill directory under each skills path. OpenCode v2 derives the skill id from
      # the directory name (frontmatter `name` is only a label), so the prefix is a rename, as in
      # superpowers.nix; Claude Code gets the plugins through the marketplace and keeps the plain names.
      opencodeSkills = lib.listToAttrs (
        lib.concatMap (
          root:
          lib.mapAttrsToList (name: _: lib.nameValuePair "proton:${name}" "${root}/${name}") (
            lib.filterAttrs (_: type: type == "directory") (builtins.readDir root)
          )
        ) (map expand skills)
      );
    in
    {
      options.monorepo-ai-plugins.enable = lib.mkEnableOption "the monorepo AI plugins" // {
        default = true;
      };

      config = lib.mkIf hmArgs.config.monorepo-ai-plugins.enable (
        lib.mkMerge [
          {
            programs.opencode.skills = opencodeSkills;
            programs.opencode.settings.instructions = map expand (profile.instructions or [ ]);
          }
          (lib.mkIf claudeCode.enable {
            programs.claude-code = {
              marketplaces.${marketplace.name} = src;
              settings.enabledPlugins = lib.listToAttrs (
                map (plugin: lib.nameValuePair "${plugin.name}@${marketplace.name}" true) marketplace.plugins
              );
            };
          })
        ]
      );
    };
}
