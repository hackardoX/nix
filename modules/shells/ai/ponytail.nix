{ inputs, ... }:
{
  flake.modules.homeManager.ponytail =
    hmArgs@{ lib, ... }:
    let
      claudeCode = hmArgs.config.programs.claude-code;
      skillsRoot = "${inputs.ponytail}/skills";

      skills = lib.mapAttrs (name: _: "${skillsRoot}/${name}") (
        lib.filterAttrs (_: type: type == "directory") (builtins.readDir skillsRoot)
      );
    in
    {
      config = lib.mkMerge [
        { programs.opencode.skills = skills; }
        (lib.mkIf claudeCode.enable { programs.claude-code.skills = skills; })
      ];
    };
}
