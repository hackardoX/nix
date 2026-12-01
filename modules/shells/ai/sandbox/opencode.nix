{
  flake.modules.homeManager.nono =
    hmArgs@{ lib, pkgs, ... }:
    let
      cfg = hmArgs.config.programs.nono;
      home = hmArgs.config.home.homeDirectory;

      opencode = lib.getExe' hmArgs.config.programs.opencode.package "opencode2";

      settings = hmArgs.config.programs.opencode.settings;

      # Only listed relaxedActions turn ask into allow; the MCP asks stay.
      relax = map (
        r:
        if r.effect == "ask" && builtins.elem r.action cfg.relaxedActions then
          r // { effect = "allow"; }
        else
          r
      );

      sandboxSettings = settings // {
        # OPENCODE_DISABLE_PROJECT_CONFIG skips the checkout's opencode.json and AGENTS.md, and the
        # session's .agents/skills only loads for the start directory (via OPENCODE_TEST_HOME). Load
        # the checkout root's instructions and skills here instead: WM_TOPLEVEL is exported by the
        # launcher (sandbox/default.nix), {env:} is expanded by OpenCode when it reads this file, and
        # missing files are skipped. Mirrors the instruction paths of the monorepo's opencode.json.
        # Append to the shared lists: quark.nix already puts its instructions file in settings.
        instructions = (settings.instructions or [ ]) ++ [
          "{env:WM_TOPLEVEL}/AGENTS.md"
          "{env:WM_TOPLEVEL}/AGENTS.local.md"
          "{env:WM_TOPLEVEL}/.agents/rules/**/*.md"
        ];
        skills = (settings.skills or [ ]) ++ [ "{env:WM_TOPLEVEL}/.agents/skills" ];
        permissions = relax (settings.permissions or [ ]) ++ [
          {
            action = "external_directory";
            resource = "*";
            effect = "allow";
          }
        ];
        agents = lib.mapAttrs (
          _: a: a // lib.optionalAttrs (a ? permissions) { permissions = relax a.permissions; }
        ) (settings.agents or { });
      };

      # Replaces ~/.config/opencode (OPENCODE_CONFIG_DIR, bug #32825): link every file it reads.
      # Names are explicit (a pure build cannot list the dir); service.json is deliberately absent.
      sandboxConfigDir = pkgs.linkFarm "opencode-sandbox-config" (
        [
          {
            name = "opencode.json";
            path = pkgs.writeText "opencode.json" (builtins.toJSON sandboxSettings);
          }
        ]
        ++
          map
            (n: {
              name = n;
              path = "${home}/.config/opencode/${n}";
            })
            [
              "AGENTS.md"
              "cli.json"
              "tui.json"
              "skills"
              "plugins"
              "package.json"
              "node_modules"
            ]
      );
    in
    {
      # Sandboxed OpenCode exists only when the opencode feature is present (module-level mkIf, so the
      # harness key is not created otherwise).
      config = lib.mkIf hmArgs.config.programs.opencode.enable {
        programs.nono.relaxedActions = [
          "shell"
          "edit"
        ];

        # --standalone: a private server, so tool execution stays inside the sandbox.
        programs.nono.harnesses.opencode = {
          description = "OpenCode agent sandbox";
          command = "${opencode} --standalone";
          env = {
            OPENCODE_DISABLE_PROJECT_CONFIG = "1";
            OPENCODE_TEST_HOME = "$WORKDIR";
            OPENCODE_CONFIG_DIR = "$XDG_STATE_HOME/opencode/sandbox-config";
            OPENCODE_CONFIG = "$XDG_STATE_HOME/opencode/sandbox-config/opencode.json";
          };
          allow = [
            "$XDG_DATA_HOME/opencode"
            "$XDG_CACHE_HOME/opencode"
            "$XDG_STATE_HOME/opencode"
            "$XDG_DATA_HOME/opentui"
            # npm content cache: the plugin update check writes it (node_runtime only grants ~/.npm read-only).
            "$HOME/.npm/_cacache"
            "$WM_WORKTREES"
            # Checkout root when the session starts in a subdirectory; needed by `workmux merge`.
            "$WM_TOPLEVEL"
          ];
          # The first is inside the read grant on $XDG_CONFIG_HOME/opencode below; the sandbox config dir
          # omits it too. The second is the shared service's registration (url and password) in the
          # writable state dir: without the deny, a session could drive the unsandboxed service through
          # its API and run tools outside nono.
          deny = [
            "$XDG_CONFIG_HOME/opencode/service.json"
            "$XDG_STATE_HOME/opencode/service.json"
          ];
          # The sandbox config dir links to this file, so TUI settings changes persist.
          allowFile = [ "$XDG_CONFIG_HOME/opencode/cli.json" ];
          read = [
            "$XDG_CONFIG_HOME/opencode"
            "$XDG_CONFIG_HOME/workmux"
            "$XDG_DATA_HOME/direnv"
            "$HOME/.claude"
            # OpenCode probes this at startup and crashes when missing.
            "$HOME/.opencode"
          ];
          extra.network = {
            open_port_range = [
              [
                49152
                65535
              ]
            ];
          };
        };

        # A real directory (symlinks to the farm entries) in the state dir that the sandbox may write,
        # which also keeps the farm in the generation: OpenCode mkdirs OPENCODE_CONFIG_DIR at startup
        # and a store path fails with EPERM.
        xdg.stateFile."opencode/sandbox-config" = {
          source = sandboxConfigDir;
          recursive = true;
        };

        xdg.stateFile."opencode/plan/.keep".text = "";
        home.shellAliases.opencode-unsandboxed = "opencode2";
      };
    };
}
