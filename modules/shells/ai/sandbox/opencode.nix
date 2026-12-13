{
  flake.modules.homeManager.nono =
    hmArgs@{ lib, pkgs, ... }:
    let
      cfg = hmArgs.config.programs.nono;
      home = hmArgs.config.home.homeDirectory;

      opencode = lib.getExe' hmArgs.config.programs.opencode.package "opencode2";

      settings = hmArgs.config.programs.opencode.settings;

      # Only listed relaxedActions turn ask into allow; the other asks stay (e.g. quark, chrome-devtools).
      relax = map (
        r:
        if r.effect == "ask" && builtins.elem r.action cfg.relaxedActions then
          r // { effect = "allow"; }
        else
          r
      );

      relaxedSettings = settings // {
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

      # Standalone lane only. OPENCODE_DISABLE_PROJECT_CONFIG skips the checkout's opencode.json and
      # AGENTS.md, and the session's .agents/skills only loads for the start directory (via
      # OPENCODE_TEST_HOME). Load the checkout root's instructions and skills here instead:
      # WM_TOPLEVEL is exported by the launcher (sandbox/default.nix), {env:} is expanded by OpenCode
      # when it reads this file, and missing files are skipped. Mirrors the instruction paths of the
      # monorepo's opencode.json. Append to the shared lists: quark.nix already puts its instructions
      # file in settings.
      sandboxSettings = relaxedSettings // {
        instructions = (settings.instructions or [ ]) ++ [
          "{env:WM_TOPLEVEL}/AGENTS.md"
          "{env:WM_TOPLEVEL}/AGENTS.local.md"
          "{env:WM_TOPLEVEL}/.agents/rules/**/*.md"
        ];
        skills = (settings.skills or [ ]) ++ [ "{env:WM_TOPLEVEL}/.agents/skills" ];
      };

      # The shared service loads each checkout's own config (AGENTS.md, skills, opencode.json), so no
      # WM_TOPLEVEL entries. The shell is a direnv wrapper: a launchd service has a static PATH, so
      # node, pnpm and Bazel would only resolve through the project's .envrc.
      serviceSettings = relaxedSettings // {
        shell = "${direnvShell}";
      };

      # Brokered git runs no hooks (sandbox/git-broker.nix), so this `git` runs the repo's pre-commit
      # hook before `git commit`, here in the session, where the project's PATH, caches and exec
      # grants are right. Everything else goes straight to nono's git shim, the next `git` on PATH.
      # Only pre-commit: other hooks (commit-msg, pre-push) and the hooks of commits made by
      # workmux do not run. The hook is found through core.hooksPath in the repo's own config (a
      # global one is not read), because `git config` is denied here and brokered git sees an empty
      # hooks path. `-n`/`--no-verify` skips it, as in git.
      gitPreCommit = pkgs.writeShellApplication {
        name = "git";
        text = ''
          self=''${0%/*}
          IFS=: read -ra dirs <<<"$PATH"
          rest=
          for d in "''${dirs[@]}"; do
            [ "$d" = "$self" ] || rest=''${rest:+$rest:}$d
          done
          shim() { PATH=$rest exec git "$@"; }
          call() { PATH=$rest git "''${pre[@]}" "$@"; }
          inhook=''${AGENT_GIT_HOOK-}

          # A hook's `git -c k=v ...` (lint-staged) would be denied by the session edge: drop it there.
          pre=()
          while [ $# -gt 0 ]; do
            case $1 in
              -c | -C | --git-dir | --work-tree | --namespace)
                [ $# -ge 2 ] || break
                if [ "$1" != -c ] || [ -z "$inhook" ]; then pre+=("$1" "$2"); fi
                shift 2 ;;
              -*) pre+=("$1"); shift ;;
              *) break ;;
            esac
          done
          sub=''${1-}
          [ $# -eq 0 ] || shift
          if [ "$sub" != commit ] || [ -n "$inhook" ]; then
            shim "''${pre[@]}" ''${sub:+"$sub"} "$@"
          fi

          # Short flags are read until the first one that takes a value (-m, -F, ...), and the next
          # argument is then that value, so a message like "-n" is not taken for a flag.
          all=
          skip=
          skipnext=
          for a in "$@"; do
            if [ -n "$skipnext" ]; then skipnext=; continue; fi
            case $a in
              --) break ;;
              --all) all=1 ;;
              --no-verify | --dry-run) skip=1 ;;
              --*) ;;
              -?*)
                c=''${a#-}
                while [ -n "$c" ]; do
                  case $c in
                    [mFCct]*)
                      if [ ''${#c} -eq 1 ]; then skipnext=1; fi
                      break ;;
                    [Su]*) break ;;
                    a*) all=1 ;;
                    n*) skip=1 ;;
                  esac
                  c=''${c#?}
                done ;;
            esac
          done
          if [ -n "$skip" ]; then shim "''${pre[@]}" commit "$@"; fi

          if ! out=$(call rev-parse --path-format=absolute --git-common-dir --show-toplevel 2>/dev/null); then
            shim "''${pre[@]}" commit "$@"
          fi
          mapfile -t repo <<<"$out"
          common=''${repo[0]-}
          top=''${repo[1]-}
          if [ -z "$top" ]; then shim "''${pre[@]}" commit "$@"; fi

          hp=
          if [ -r "$common/config" ]; then
            core=
            while IFS= read -r l || [ -n "$l" ]; do
              t=''${l//[[:space:]]/}
              case ''${t,,} in
                "[core]") core=1 ;;
                "["*) core= ;;
                hookspath=*) [ -z "$core" ] || hp=''${l#*=} ;;
              esac
            done <"$common/config"
          else
            echo "git: cannot read $common/config, core.hooksPath not checked" >&2
          fi
          hp=''${hp#"''${hp%%[![:space:]]*}"}
          hp=''${hp%"''${hp##*[![:space:]]}"}
          hp=''${hp//\"/}
          case $hp in
            "") dir=$common/hooks ;;
            /*) dir=$hp ;;
            *) dir=$top/$hp ;;
          esac

          hook=$dir/pre-commit
          if [ -x "$hook" ]; then
            # The hook sees the index, which `commit -a` only fills afterwards.
            [ -z "$all" ] || call add -u
            rc=0
            (cd "$top" && AGENT_GIT_HOOK=1 "$hook") || rc=$?
            if [ "$rc" -ne 0 ]; then
              echo "git: pre-commit hook failed (exit $rc), no commit created" >&2
              exit "$rc"
            fi
          fi
          shim "''${pre[@]}" commit "$@"
        '';
      };

      # `shell` must be an executable path whose name is not zsh (OpenCode then calls it as
      # `<shell> -c <command>`). direnv prints nothing for a blocked .envrc and cannot allow one
      # here, so the shell then starts without the project environment.
      direnvShell = pkgs.writeShellScript "opencode-direnv-shell" ''
        # nono puts its command shims (git, glab, workmux) first on PATH. A project environment can
        # replace PATH or put its own tools before them, so put them back in front.
        shims=
        IFS=:
        for dir in $PATH; do
          case $dir in
            */nono-shim-* | */nono-tool-sandbox-*) shims=''${shims:+$shims:}$dir ;;
          esac
        done
        unset IFS
        eval "$(${lib.getExe pkgs.direnv} export bash 2>/dev/null)" || true
        if [ -n "$shims" ]; then PATH=$shims:$PATH; fi
        PATH=${gitPreCommit}/bin:$PATH
        # OpenCode passes +o nomatch to zsh itself (unmatched globs stay literal, as in bash).
        if [ "''${1-}" = -c ]; then
          shift
          exec /bin/zsh +o nomatch -c "$@"
        fi
        exec /bin/zsh "$@"
      '';

      # Replaces ~/.config/opencode (OPENCODE_CONFIG_DIR, bug #32825): link every file it reads.
      # Names are explicit (a pure build cannot list the dir). The standalone lane omits service.json
      # on purpose; the service links it (its password and settings live there).
      configDir =
        name: json: extraLinks:
        pkgs.linkFarm name (
          [
            {
              name = "opencode.json";
              path = pkgs.writeText "opencode.json" (builtins.toJSON json);
            }
          ]
          ++
            map
              (n: {
                name = n;
                path = "${home}/.config/opencode/${n}";
              })
              (
                [
                  "AGENTS.md"
                  "cli.json"
                  "tui.json"
                  "skills"
                  "plugins"
                  "package.json"
                  "node_modules"
                ]
                ++ extraLinks
              )
        );

      sandboxConfigDir = configDir "opencode-sandbox-config" sandboxSettings [ ];
      serviceConfigDir = configDir "opencode-service-config" serviceSettings [ "service.json" ];

      # Shared by the standalone and service harnesses.
      stateAllow = [
        "$XDG_DATA_HOME/opencode"
        "$XDG_CACHE_HOME/opencode"
        "$XDG_STATE_HOME/opencode"
        "$XDG_DATA_HOME/opentui"
        # npm content cache: the plugin update check writes it (node_runtime only grants ~/.npm read-only).
        "$HOME/.npm/_cacache"
      ];
      configRead = [
        "$XDG_CONFIG_HOME/opencode"
        "$XDG_CONFIG_HOME/workmux"
        "$XDG_DATA_HOME/direnv"
        "$HOME/.claude"
        # OpenCode probes this at startup and crashes when missing.
        "$HOME/.opencode"
      ];
      openPorts = {
        open_port_range = [
          [
            49152
            65535
          ]
        ];
      };

      stateHome = hmArgs.config.xdg.stateHome;
      isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
      serviceLabel = "org.nix-community.home.opencode-service";
      serviceLogs = "${stateHome}/opencode-service";

      # Runs outside the sandbox, from launchd.
      serviceRunner = pkgs.writeShellApplication {
        name = "opencode-service";
        runtimeInputs = [ pkgs.coreutils ];
        text = ''
          # Wait for the sops-rendered nono profile (it may land after login).
          profile_file=${lib.escapeShellArg hmArgs.config.sops.templates."nono-opencode-service.json".path}
          for _ in $(seq 1 30); do [ -s "$profile_file" ] && break; sleep 1; done
          if [ ! -s "$profile_file" ]; then
            echo "opencode-service: nono profile missing" >&2
            exit 1
          fi

          # launchd's environment is minimal; nono's profile expands $XDG_* variables.
          export XDG_CONFIG_HOME=${lib.escapeShellArg hmArgs.config.xdg.configHome}
          export XDG_DATA_HOME=${lib.escapeShellArg hmArgs.config.xdg.dataHome}
          export XDG_CACHE_HOME=${lib.escapeShellArg hmArgs.config.xdg.cacheHome}
          export XDG_STATE_HOME=${lib.escapeShellArg stateHome}
          TMPDIR="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)"
          export TMPDIR

          # Start through zsh, which reads /etc/zshenv and ~/.zshenv like any shell: nix-darwin's PATH
          # (node, npx and the tools of the nix profiles; launchd's PATH has none of them) and NIX_*
          # variables, and Home Manager's session variables (SSH_AUTH_SOCK, which the git broker's ssh
          # credential reads from nono's environment, API keys, and the secrets read from the sops
          # files). The guards zsh sets there also stop the tool shells from resetting the PATH that
          # nono prefixes with its command shims (git, glab, workmux). The session variables are
          # sourced again for hosts without programs.zsh (a no-op when ~/.zshenv already did).
          # nono's deny_vars still keeps tokens and passwords out of the sandboxed children.
          exec /bin/zsh -c '. "$1"; shift; exec "$@"' zsh \
            ${hmArgs.config.home.sessionVariablesPackage}/etc/profile.d/hm-session-vars.sh \
            ${cfg.launchers.opencode-service}
        '';
      };

      # What `opencode` runs. Inside the trusted roots it attaches to the sandboxed shared service, so
      # the phone and every laptop client see the same sessions. Outside them it runs the per-session
      # standalone sandbox, because the service cannot write there.
      client = pkgs.writeShellApplication {
        name = "opencode-client";
        runtimeInputs = [
          pkgs.jq
          pkgs.coreutils
        ];
        text = ''
          dir=$(pwd -P)

          inside=
          for root in ${lib.escapeShellArgs cfg.trustedRoots}; do
            root=$(realpath -m -- "$root")
            case "$dir" in
              "$root" | "$root"/*) inside=1 ;;
            esac
          done

          if [ -z "$inside" ]; then
            # --allow-cwd would grant this directory read-write: never the whole home directory or /.
            if [ "$dir" = / ] || [ "$dir" = "$(realpath -- "$HOME")" ]; then
              echo "opencode: not starting in $dir: the sandbox would be able to write all of it." >&2
              echo "opencode: cd into a project folder first." >&2
              exit 1
            fi
            exec ${cfg.launchers.opencode} "$@"
          fi

          # Never let the client auto-start a service: that one would run outside the sandbox.
          registration=${lib.escapeShellArg stateHome}/opencode/service.json
          url=$(jq -r '.url // empty' "$registration" 2>/dev/null || true)
          pid=$(jq -r '.pid // empty' "$registration" 2>/dev/null || true)
          password=$(jq -r '.password // empty' "$registration" 2>/dev/null || true)
          if [ -z "$url" ] || [ -z "$password" ] || [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
            echo "opencode: the sandboxed service is not running." >&2
            echo "opencode: start it with: launchctl kickstart gui/$(id -u)/${serviceLabel}" >&2
            echo "opencode: logs: ${serviceLogs}/" >&2
            exit 1
          fi

          OPENCODE_PASSWORD=$password
          export OPENCODE_PASSWORD
          exec ${opencode} --server "$url" "$@"
        '';
      };
    in
    {
      # Sandboxed OpenCode exists only when the opencode feature is present (module-level mkIf, so the
      # harness key is not created otherwise).
      config = lib.mkIf hmArgs.config.programs.opencode.enable {
        programs.nono.relaxedActions = [
          "shell"
          "edit"
        ];

        # --standalone: a private server, so tool execution stays inside the sandbox. Used outside the
        # trusted roots (see `client`).
        programs.nono.harnesses.opencode = {
          description = "OpenCode agent sandbox";
          # `opencode` is the client below.
          alias = "opencode-standalone";
          command = "${opencode} --standalone";
          env = {
            OPENCODE_DISABLE_PROJECT_CONFIG = "1";
            OPENCODE_TEST_HOME = "$WORKDIR";
            OPENCODE_CONFIG_DIR = "$XDG_STATE_HOME/opencode/sandbox-config";
            OPENCODE_CONFIG = "$XDG_STATE_HOME/opencode/sandbox-config/opencode.json";
          };
          allow = stateAllow ++ [
            # Checkout root when the session starts in a subdirectory outside the trusted roots; needed
            # by `workmux merge`.
            "$WM_TOPLEVEL"
          ];
          # The first is inside the read grant on $XDG_CONFIG_HOME/opencode below; the sandbox config dir
          # omits it too. The second is the shared service's registration (url and password) in the
          # writable state dir: without the deny, a session could drive the service through its API.
          deny = [
            "$XDG_CONFIG_HOME/opencode/service.json"
            "$XDG_STATE_HOME/opencode/service.json"
          ];
          # The sandbox config dir links to this file, so TUI settings changes persist.
          allowFile = [ "$XDG_CONFIG_HOME/opencode/cli.json" ];
          read = configRead;
          extra.network = openPorts;
        };

        # One shared server for the laptop clients and the phone (`opencode2 pair`), run by launchd
        # (below). It serves every project, so it gets the trusted roots as its write grant and loads
        # each checkout's own config.
        # Unlike the standalone profile, no service.json deny: the service writes its registration there.
        programs.nono.harnesses.opencode-service = {
          description = "OpenCode shared service sandbox";
          command = "${opencode} serve --service";
          env = {
            OPENCODE_CONFIG_DIR = "$XDG_STATE_HOME/opencode/service-config";
            OPENCODE_CONFIG = "$XDG_STATE_HOME/opencode/service-config/opencode.json";
          };
          allow = stateAllow ++ [ "$XDG_DATA_HOME/devenv" ];
          read = configRead;
          extra.network = openPorts;
        };

        programs.nono.opencodeClient = client;

        # Real directories (symlinks to the farm entries) in the state dir that the sandbox may write,
        # which also keeps the farms in the generation: OpenCode mkdirs OPENCODE_CONFIG_DIR at startup
        # and a store path fails with EPERM.
        xdg.stateFile."opencode/sandbox-config" = {
          source = sandboxConfigDir;
          recursive = true;
        };
        xdg.stateFile."opencode/service-config" = {
          source = serviceConfigDir;
          recursive = true;
        };

        # The service's working directory (granted by --allow-cwd, so it must stay harmless) and its
        # log directory (launchd cannot create one).
        xdg.stateFile."opencode/service-cwd/.keep".text = "";
        xdg.stateFile."opencode-service/.keep".text = "";

        launchd.agents.opencode-service = lib.mkIf isDarwin {
          enable = true;
          config = {
            ProgramArguments = [ "${serviceRunner}/bin/opencode-service" ];
            WorkingDirectory = "${stateHome}/opencode/service-cwd";
            RunAtLoad = true;
            # `serve --service` exits 0 at once when a healthy service already answers (the cutover from
            # an unsandboxed one), so launchd keeps retrying until that one is stopped.
            KeepAlive = true;
            ThrottleInterval = 10;
            StandardOutPath = "${serviceLogs}/service.log";
            StandardErrorPath = "${serviceLogs}/service.err.log";
          };
        };

        xdg.stateFile."opencode/plan/.keep".text = "";
        home.shellAliases = {
          opencode = "${client}/bin/opencode-client";
          opencode-unsandboxed = "opencode2 --standalone";
        };
      };
    };
}
