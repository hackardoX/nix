{ inputs, ... }:
{
  flake.modules.homeManager.workmux =
    hmArgs@{ lib, pkgs, ... }:
    let
      workmux =
        inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.workmux.overrideAttrs
          (old: rec {
            # PR raine/workmux#396 and private_paths, built from the fork's branch.
            version = "0.1.290";
            src = inputs.workmux-devenv;
            cargoDeps = pkgs.rustPlatform.fetchCargoVendor {
              inherit src;
              hash = "sha256-C8dolDH3C/tWvQV0vQvvaYmy8jjVJ2EVdoGVfNwzrpo=";
            };
            # Skip the failing upstream test suite.
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/multiplexer/handshake.rs \
                --replace-fail "HANDSHAKE_TIMEOUT_SECS: u64 = 5;" "HANDSHAKE_TIMEOUT_SECS: u64 = 120;"
            '';
          });
    in
    {
      imports = [
        {
          # Other modules add to the generated config (workmux/sandbox.nix).
          options.programs.workmux.settings = lib.mkOption {
            inherit (pkgs.formats.yaml { }) type;
            default = { };
            description = "Contents of ~/.config/workmux/config.yaml.";
          };
        }
      ];

      home.packages = [ workmux ];
      home.shellAliases.wm = "workmux";

      programs.git.ignores = [
        ".workmux.yaml"
      ];

      programs.workmux.settings = {
        agent = lib.mkDefault "opencode";
        # `type` gives the `opencode2` binary the OpenCode profile (status tracking, --prompt,
        # --continue), which workmux otherwise picks from the executable's name.
        agents.opencode = {
          command = "opencode2";
          type = "opencode";
        };
        auto_name.command = "opencode2 run";
        base_branch = "auto";
        merge_strategy = "rebase";
        nerdfont = true;
        worktree_dir = "${hmArgs.config.xdg.stateHome}/workmux/worktrees/{project}";
        panes = [
          {
            command = "<agent>";
            focus = true;
          }
        ];
        # post_create = [
        #   ''git ls-files -z -- ':(glob)**/.envrc' | while IFS= read -r -d "" f; do direnv allow "$f" && direnv exec "$(dirname "$f")" true; done''
        # ];
      };

      xdg.configFile."workmux/config.yaml".source =
        (pkgs.formats.yaml { }).generate "workmux-config.yaml"
          hmArgs.config.programs.workmux.settings;

      xdg.configFile."opencode/plugins/workmux-status" = {
        enable = hmArgs.config.programs.opencode.enable;
        # The package output ships no resources/; the plugin only exists in the source tree.
        source = "${workmux.src}/resources/opencode/v2/workmux-status";
        recursive = true;
      };
    };
}
