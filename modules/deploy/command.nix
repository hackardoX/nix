{
  config,
  inputs,
  lib,
  ...
}:
{
  flake.modules.homeManager.shell =
    hmArgs@{
      pkgs,
      ...
    }:
    let
      aliases = lib.listToAttrs (
        map (node: lib.nameValuePair (lib.toLower node) node) (lib.attrNames config.flake.deploy.nodes)
      );

      aliasNames = lib.attrNames aliases;

      caseArms = lib.concatMapStringsSep "\n" (
        alias: "  ${alias}) node=${lib.escapeShellArg aliases.${alias}} ;;"
      ) aliasNames;

      deployRs = inputs.deploy-rs.packages.${pkgs.stdenv.hostPlatform.system}.deploy-rs;

      deployCommand = pkgs.writeShellApplication {
        name = "deploy";
        text = ''
          usage() {
            echo "usage: deploy <alias> [deploy-rs flags...]" >&2
            echo "aliases: ${lib.concatStringsSep ", " aliasNames}" >&2
          }

          if [ "$#" -eq 0 ]; then
            usage
            exit 1
          fi

          target="''${1,,}"
          shift

          case "$target" in
          ${caseArms}
            *)
              usage
              exit 1
              ;;
          esac

          # deploy-rs would run `nix flake check` on the whole flake (it cannot scope checks to one
          # node); the Checks and Build workflows already cover that in CI.
          exec ${lib.getExe deployRs} "${hmArgs.config.programs.nh.flake}#$node" --skip-checks "$@"
        '';
      };
    in
    {
      home.packages = [ deployCommand ];
    };
}
