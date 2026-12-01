{ inputs, ... }:
{
  flake.modules.homeManager.nono =
    hmArgs@{ lib, pkgs, ... }:
    let
      cfg = hmArgs.config.programs.nono;

      nono = inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.nono;

      # Seatbelt regexes have no case-insensitive flag, and APFS ignores case: write each letter as a
      # [Aa] class. Regex metacharacters (e.g. "\\.") pass through unchanged.
      anyCase =
        s:
        lib.concatStrings (
          map (
            c:
            let
              upper = lib.toUpper c;
              lower = lib.toLower c;
            in
            if upper == lower then c else "[${upper}${lower}]"
          ) (lib.stringToCharacters s)
        );

      profilePath = name: hmArgs.config.sops.templates."nono-${name}.json".path;

      # The standalone lane may start outside the trusted roots, in a subdirectory (e.g.
      # project/calendar/web). Brokered git run by workmux works in the checkout root
      # (`workmux merge` runs `git switch main` there), and nono limits it to what the session can
      # write, so the root must be granted too.
      toplevelDir = pkgs.writeShellScriptBin "workmux-toplevel-dir" ''
        ${lib.getExe pkgs.git} rev-parse --show-toplevel 2>/dev/null || echo /var/empty
      '';

      # nono's terminal approval backend reads /dev/tty, which a launchd service lacks, so there every
      # `approve` rule would be denied. Moves the rules into `allow`; `deny` rules and defaults stay.
      # An edge can be a plain string ("deny"), or have no invocation_policy (a sandbox only).
      allowApproved =
        policy:
        removeAttrs policy [ "approve" ]
        // lib.optionalAttrs (policy ? approve) { allow = (policy.allow or [ ]) ++ policy.approve; };

      approveToAllow =
        policies:
        policies
        // lib.optionalAttrs (policies ? commands) {
          commands = lib.mapAttrs (
            _: command:
            command
            // lib.optionalAttrs (command ? from) {
              from = lib.mapAttrs (
                _: edge:
                if edge ? invocation_policy then
                  edge // { invocation_policy = allowApproved edge.invocation_policy; }
                else
                  edge
              ) command.from;
            }
          ) policies.commands;
        };

      # Prints the profile as pretty JSON with sops placeholders instead of secret values, so it can
      # be shared with someone who does not use nix. The placeholders are hashes, not secrets.
      profileExporter =
        name:
        pkgs.writeShellScriptBin "nono-profile-${name}" ''
          exec ${lib.getExe pkgs.jq} . ${
            pkgs.writeText "nono-${name}.json" hmArgs.config.sops.templates."nono-${name}.json".content
          }
        '';

      mkProfile =
        name: a:
        lib.recursiveUpdate (
          {
            meta = {
              inherit name;
              inherit (a) description;
            };
            extends = "default";

            groups.include = [
              "nix_runtime"
              "user_caches_macos"
              "node_runtime"
              "rust_runtime"
              "python_runtime"
              "go_runtime"
              "unlink_protection"
            ];

            workdir.access = "readwrite";

            environment = {
              set_vars = a.env // cfg.env;
              # Set vars (cfg.env and harness env) bypass deny_vars on purpose.
              deny_vars = [
                "*_TOKEN"
                "*SECRET*"
                "*PASSWORD*"
                "SSH_AUTH_SOCK"
              ];
            };

            filesystem = {
              allow = [ "$HOME/.cargo" ] ++ a.allow;
              read = cfg.readPaths ++ a.read;
              unix_socket = [ "/nix/var/nix/daemon-socket/socket" ];
              deny = [
                "$XDG_CONFIG_HOME/nono"
                "$XDG_CONFIG_HOME/sops"
                "$XDG_CONFIG_HOME/sops-nix"
                "$TMPDIR/secrets.d"
                "$TMPDIR/proton-pass-agent"
              ]
              ++ a.deny;
            }
            // lib.optionalAttrs (a.allowFile != [ ]) {
              # nono's key for single-file read+write grants.
              allow_file = a.allowFile;
            };

            network = {
              network_profile = "developer";
              allow_domain = [ "*" ];
            };

            # Stops planted project config running unsandboxed later: hooks, MCP servers,
            # workmux pane commands and hooks. Static regex: the workdir is only known at
            # launch. APFS is case-insensitive, so each name uses bracket classes.
            # The session never writes .git itself (git writes go through the broker, which
            # has its own sandbox). .git stays readable: nono refuses to run a brokered command
            # (e.g. `git worktree prune`, cwd .git) in a directory the session cannot access.
            # The .git rule also stops a rewritten linked-worktree
            # .git file that points gitdir: at a session-controlled config (fsmonitor,
            # hooksPath). .workmux.yaml/.yml would run pane commands and hooks when the user
            # later runs workmux.
            # OpenCode's config dirs (OPENCODE_CONFIG_DIR, built by sandbox/opencode.nix: sandbox-config
            # for the standalone lane, service-config for the shared service) are real dirs in the
            # writable state dir: without this the session could replace its links (e.g. set
            # session.permissions autoaccept). Home Manager writes them from outside.
            # OpenCode's own project config (opencode.json(c), .opencode/) is denied like .claude: the
            # shared service loads it for every checkout and the TUI client runs its plugins unsandboxed.
            # The last rule re-allows the cache dir (Seatbelt: the last matching rule wins): tools
            # create these names there as plain files and links, e.g. Bazel's execroot symlink
            # forest links the workspace's .claude and .git. Nothing in a cache is run unsandboxed.
            # The iokit-open rule lets Bazel's server register for system power events
            # (IORegisterForSystemPower); without it the server dies with
            # "CHECK failed: (suspend_state.connect_port) != (0)".
            unsafe_macos_seatbelt_rules = [
              ''(allow iokit-open (iokit-user-client-class "RootDomainUserClient"))''
              ''(deny file-write* (regex #"/${anyCase "\\.claude"}(/.*)?$"))''
              ''(deny file-write* (regex #"/${anyCase "\\.mcp\\.json"}$"))''
              ''(deny file-write* (regex #"/${anyCase "\\.workmux\\.y"}(${anyCase "a"})?${anyCase "ml"}$"))''
              ''(deny file-write* (regex #"/${anyCase "\\.git"}(/.*)?$"))''
              ''(deny file-write* (regex #"/${anyCase "opencode/sandbox-config"}(/.*)?$"))''
              ''(deny file-write* (regex #"/${anyCase "opencode/service-config"}(/.*)?$"))''
              ''(deny file-write* (regex #"/${anyCase "opencode\\.json"}(${anyCase "c"})?$"))''
              ''(deny file-write* (regex #"/${anyCase "\\.opencode"}(/.*)?$"))''
              ''(allow file-write* (subpath "${hmArgs.config.xdg.cacheHome}"))''
            ];
          }
          // lib.optionalAttrs (cfg.commandPolicies != { }) {
            command_policies =
              if a.autoApprove then approveToAllow cfg.commandPolicies else cfg.commandPolicies;
          }
        ) a.extra;
    in
    {
      config = {
        # Every project under the two roots (the nix repo included) and every workmux worktree. Passed as
        # launcher flags, not in the profile. The shared OpenCode service serves every project, so it
        # needs all of them.
        programs.nono.trustedRoots = [
          "${hmArgs.config.home.homeDirectory}/GitHub"
          "${hmArgs.config.home.homeDirectory}/GitLab"
          "${hmArgs.config.xdg.stateHome}/workmux/worktrees"
        ];

        programs.nono.launchers = lib.mapAttrs (
          name: a:
          pkgs.writeShellScript "nono-${name}" ''
            export WM_TOPLEVEL=$(${lib.getExe toplevelDir})
            exec ${nono}/bin/nono run --silent --profile ${profilePath name} --allow-cwd ${
              lib.concatMapStringsSep " " (d: "--allow ${lib.escapeShellArg d}") cfg.trustedRoots
            } -- ${a.command} "$@"
          ''
        ) cfg.harnesses;

        home.packages = [
          nono
          toplevelDir
        ]
        ++ lib.mapAttrsToList (name: _: profileExporter name) cfg.harnesses;

        # Rendered at activation so secret hosts stay out of the store.
        # Unconditional: gating on harness values (env holds sops placeholders) recurses via sops.placeholder.
        sops.templates = lib.mapAttrs' (
          name: a: lib.nameValuePair "nono-${name}.json" { content = builtins.toJSON (mkProfile name a); }
        ) cfg.harnesses;

        # Interactive shells only, so scripts fail closed.
        home.shellAliases = lib.mapAttrs' (
          name: a: lib.nameValuePair a.alias "${cfg.launchers.${name}}"
        ) cfg.harnesses;
      };
    };
}
