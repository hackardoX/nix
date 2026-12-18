{ inputs, ... }:
{
  imports = [ inputs.git-hooks.flakeModule ];

  perSystem =
    { config, ... }:
    {
      make-shells.default = {
        packages = [ config.pre-commit.settings.package ];
        shellHook = config.pre-commit.installationScript;
      };
      pre-commit.check.enable = true;
    };
}
