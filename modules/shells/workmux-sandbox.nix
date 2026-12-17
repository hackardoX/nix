# Runs workmux agent panes in a Lima VM (one VM per repository) instead of nono.
# Not verified at runtime: see "workmux sandbox (Lima)" in ai/WORKFLOW.md.
{
  config,
  inputs,
  lib,
  ...
}:
{
  flake.modules.homeManager.workmux-sandbox =
    hmArgs@{ pkgs, ... }:
    let
      workmuxState = "${hmArgs.config.xdg.stateHome}/workmux";

      # Real files that the VM mounts. Home Manager links would dangle there: they point into the
      # host's /nix/store. The activation script below writes them.
      guestDir = "${workmuxState}/guest";
      # OPENCODE_CONFIG_DIR of the guest. It replaces ~/.config/opencode, so everything OpenCode
      # reads from there is copied in by the activation script. Writable, because OpenCode writes
      # next to its config (service.json).
      guestOpencodeConfig = "${workmuxState}/guest-opencode";
      # Mounted over the guest's ~/.local/share/opencode instead of the host's, which holds the
      # session database. The activation script copies the legacy provider logins (auth.json) in.
      guestOpencodeData = "${workmuxState}/guest-opencode-data";
      hostOpencodeConfig = "${hmArgs.config.xdg.configHome}/opencode";

      # The host's SSH agent: whichever password manager puts its socket in SSH_AUTH_SOCK (Proton
      # Pass on the work laptop, 1Password on the personal one). Git auth and signing in the VM use it.
      hostAgentSocket = hmArgs.config.home.sessionVariables.SSH_AUTH_SOCK or null;
      # Where the VM sees it, the same path in every session. Lima's `ssh.forwardAgent` hands each
      # `limactl shell` session its own socket, which dies with that session and is only set when the
      # instance's ssh master was started with it, so the long-lived OpenCode service ends up with a
      # dead one. A reverse socket forward lives as long as the VM does.
      guestAgentSocket = "/tmp/host-ssh-agent.sock";

      # What `ssh` reads on the host for the forges: one key per forge (`IdentityFile <pub>` with
      # `IdentitiesOnly yes`), so it does not offer every key the agent holds (servers drop the
      # connection after a few refused keys). The gitlab and github modules render them as sops
      # templates, because the host names are secrets. The VM has no ~/.ssh from the host, so the
      # activation script copies the rendered blocks and the public keys they name into the guest dir,
      # with the key paths rewritten to there.
      forgeSshTemplates = lib.filter (name: hmArgs.config.sops.templates ? ${name}) [
        "forge-gitlab-config"
        "forge-github-config"
      ];
      guestSshConfig = pkgs.writeShellScript "workmux-guest-ssh-config" ''
        out=$1
        shift
        : > "$out.tmp"
        for template in "$@"; do
          if [ -f "$template" ]; then
            ${lib.getExe pkgs.gnused} 's#${hmArgs.config.home.homeDirectory}/.ssh/#${guestDir}/#g' "$template" >> "$out.tmp"
          fi
        done
        mv "$out.tmp" "$out"
      '';

      # The project's environment (a devenv shell, `use flake`) comes from its `.envrc`, which direnv
      # evaluates when the agent starts (`agentStart`). Not workmux's `toolchain`: that only knows
      # `flake.nix` and `devbox.json` and wraps the agent in `nix develop` / `devbox run`, so it would
      # skip the devenv projects and ignore `.envrc`. direnv reads its config from DIRENV_CONFIG
      # (`sandbox.env`): this dir, which the VM mounts like the other guest files.
      guestDirenvToml = pkgs.writeText "workmux-guest-direnv.toml" ''
        [global]
        # Status lines ("loading", the env diff) stay out of the pane; errors and the build output
        # of the .envrc itself still show.
        log_format = "-"

        [whitelist]
        # The VM is the boundary and the agent can run anything in it anyway, so every .envrc under
        # the mounted checkouts counts as allowed. The VM's own home is not under this prefix.
        prefix = [ "${hmArgs.config.home.homeDirectory}" ]
      '';
      guestDirenvrc = pkgs.writeText "workmux-guest-direnvrc" ''
        # nix-direnv, as on the host (programs.direnv.nix-direnv). The provisioning builds it.
        if [ -f "$HOME/.local/share/workmux-tools/nix-direnv/share/nix-direnv/direnvrc" ]; then
          source "$HOME/.local/share/workmux-tools/nix-direnv/share/nix-direnv/direnvrc"
        fi

        # The checkout is shared with the macOS host, whose direnv keeps its own profiles in .direnv
        # there. The VM keeps its profiles in its home instead, named after the directory.
        direnv_layout_dir() {
          printf '%s\n' "$HOME/.cache/direnv/layouts/$(printf '%s' "$PWD" | sha1sum | cut -d' ' -f1)"
        }
      '';
      # The agent command in the VM. direnv's environment goes into this process, so the agent and
      # every command it runs have the project's tools. That is the environment of this pane's
      # directory, so OpenCode runs standalone: its shared service would keep the environment (and the
      # DEVENV_ROOT) of whichever pane started it, for every other worktree.
      agentStart = pkgs.writeText "workmux-guest-agent-start" ''
        #!/bin/bash
        if command -v direnv >/dev/null 2>&1; then
          if exports=$(direnv export bash); then
            eval "$exports"
          else
            echo "workmux-sandbox: direnv failed, starting without the project environment" >&2
          fi
        fi
        exec "$HOME/.local/bin/opencode2" --standalone "$@"
      '';

      guestGitconfig = pkgs.writeText "workmux-guest-gitconfig" ''
        [user]
          signingkey = ${guestDir}/git_signature.pub
        [gpg]
          format = ssh
        [commit]
          gpgsign = true
        [core]
          sshCommand = ssh -F ${guestDir}/ssh_config -o StrictHostKeyChecking=accept-new
        [hook "signoff"]
          event = prepare-commit-msg
          command = ${guestDir}/signoff-hook
      '';

      # Same trailer as the host's `hook.signoff` (git/signature.nix), for the guest's git.
      guestSignoffHook = pkgs.writeText "workmux-guest-signoff-hook" ''
        #!/bin/sh
        echo "Signing off commit"
        git interpret-trailers --if-exists doNothing --trailer \
          "Signed-off-by: $(git config user.name) <$(git config user.email)>" \
          --in-place "$1"
      '';

      # The VM is the boundary, so shell and edit stop asking. Instructions stay on the host: they
      # are store files.
      relax = map (
        r:
        if
          r.effect == "ask"
          && builtins.elem r.action [
            "shell"
            "edit"
          ]
        then
          r // { effect = "allow"; }
        else
          r
      );
      hostSettings = hmArgs.config.programs.opencode.settings;
      hostMcp = hostSettings.mcp.servers or { };

      # Where the VM reaches the host's own 127.0.0.1 (Lima's user-mode network, the default that
      # workmux uses; the subnet is fixed). `host.lima.internal` is the same address, but Figma and
      # Chrome refuse a Host header that is not an IP, so the servers below must use the IP.
      hostLoopback = "192.168.5.2";
      viaHost = lib.replaceStrings [ "//127.0.0.1:" ] [ "//${hostLoopback}:" ];

      # Servers that run through npx keep their caches in host paths. The guest gets its own. Their
      # URLs on the host's loopback (Chrome's debug port) go through the host's address instead.
      guestCommand =
        server: prefix:
        server
        // {
          command = lib.init server.command ++ [
            (
              prefix
              +
                lib.replaceStrings
                  [
                    "${hmArgs.config.xdg.cacheHome}/opencode/npm"
                    "${hmArgs.config.xdg.stateHome}/opencode/slack-mcp"
                  ]
                  [
                    "$HOME/.cache/opencode/npm"
                    "$HOME/.local/state/opencode/slack-mcp"
                  ]
                  (viaHost (lib.last server.command))
            )
          ];
        };
      # The server answers the MCP handshake only after it has built its users and channels caches.
      # Cold, that takes minutes for the Proton workspace, and OpenCode gives up after 30 s and kills
      # the server before it writes them, so it would never finish. So the first start copies the
      # host's caches (staged by the activation script) when the VM has none, which takes seconds.
      # The longer startup timeout covers a cache that is missing or too old.
      slackCaches = [
        "users_cache.json"
        "channels_cache_v2.json"
      ];
      slackSeed = "${guestDir}/slack-mcp";
      guestSlack =
        guestCommand hostMcp.slack ''d="$HOME/.local/state/opencode/slack-mcp"; mkdir -p "$d"; for f in ${lib.concatStringsSep " " slackCaches}; do [ -e "$d/$f" ] || install -m 0600 ${slackSeed}/$f "$d/$f" 2>/dev/null || :; done; ''
        // {
          timeout.startup = 300000;
        };

      # Quark's server is a host directory (~/.quark-mcp, JavaScript with its dependencies bundled).
      # The activation script copies it next to the other guest files, which the VM mounts read
      # only at the same path. It writes its log into the working directory, so that is in the guest
      # home.
      quarkApp = "${guestDir}/quark-mcp";
      guestQuark = removeAttrs hostMcp.quark [ "cwd" ] // {
        command = [
          "/bin/sh"
          "-c"
          ''mkdir -p "$HOME/.local/state/opencode/quark-mcp" && cd "$HOME/.local/state/opencode/quark-mcp" && exec node ${quarkApp}/bin/cli.js''
        ];
      };
      # Its agent instructions are a real file in the host config dir (sops, never in the store).
      # The other `instructions` entries are store paths of the host and do not exist in the guest.
      hostQuarkInstructions = "${hostOpencodeConfig}/quark-instructions.md";
      guestInstructions = lib.optional (lib.elem hostQuarkInstructions (
        hostSettings.instructions or [ ]
      )) "${guestOpencodeConfig}/quark-instructions.md";

      guestOpencodeJson = pkgs.writeText "workmux-guest-opencode.json" (
        builtins.toJSON (
          removeAttrs hostSettings [ "instructions" ]
          // {
            # figma and chrome-devtools attach to Figma and to the debug Chrome on the host's
            # loopback (127.0.0.1:3845 and :51222), which the VM reaches at `hostLoopback`.
            mcp.servers =
              lib.optionalAttrs (hostMcp ? atlassian) { inherit (hostMcp) atlassian; }
              // lib.optionalAttrs (hostMcp ? slack) { slack = guestSlack; }
              // lib.optionalAttrs (hostMcp ? figma) {
                figma = hostMcp.figma // {
                  url = viaHost hostMcp.figma.url;
                };
              }
              // lib.optionalAttrs (hostMcp ? chrome-devtools) {
                chrome-devtools = guestCommand hostMcp.chrome-devtools "";
              }
              // lib.optionalAttrs (hostMcp ? quark) { quark = guestQuark; };
            permissions = relax (hostSettings.permissions or [ ]) ++ [
              {
                action = "external_directory";
                resource = "*";
                effect = "allow";
              }
            ];
            agents = lib.mapAttrs (
              _: a: a // lib.optionalAttrs (a ? permissions) { permissions = relax a.permissions; }
            ) (hostSettings.agents or { });
          }
          # The host config sets apiKey to the bare name LUMO_API_KEY. OpenCode sends that string
          # itself as the bearer token (12 characters, so Lumo answers 401), and it wins over
          # auth.json. `{env:...}` reads the variable that env_passthrough hands to the VM.
          // lib.optionalAttrs (guestInstructions != [ ]) { instructions = guestInstructions; }
          // lib.optionalAttrs ((hostSettings.provider or { }) ? proton-lumo) {
            provider = lib.recursiveUpdate hostSettings.provider {
              proton-lumo.options.apiKey = "{env:${config.flake.meta.aiProviders.lumo.apiKeyEnv}}";
            };
          }
        )
      );

      # Secrets that the host shell exports at login (home.sessionVariables, read from sops). They are
      # passed by name, so no value reaches the Nix store. The nono sessions get the same ones.
      hostVars = hmArgs.config.home.sessionVariables;
      secretVars = lib.filter (n: hostVars ? ${n}) [
        "OPENVIKING_API_KEY"
        "SLACK_MCP_XOXC_TOKEN"
        "SLACK_MCP_XOXD_TOKEN"
        "GITLAB_HOST"
      ];

      # The restricted agent tokens (what the nono broker used) reach the VM under their own names.
      # The shell already exports the personal tokens as GH_TOKEN, GITHUB_TOKEN and GITLAB_TOKEN;
      # those stay on the host. The gh and glab wrappers in the guest map these two onto them.
      agentTokens = lib.filterAttrs (_: secret: hmArgs.config.sops.secrets ? ${secret}) {
        AGENT_GITHUB_TOKEN = "github/agent_api_token";
        AGENT_GITLAB_TOKEN = "gitlab/agent_api_token";
      };

      # cli.json is mutable on the host (TUI settings). A `file://` plugin points into the host's
      # ~/.config/opencode (a host app's plugin) and cannot load in the guest.
      guestCliJson = pkgs.writeShellScript "workmux-guest-cli-json" ''
        ${lib.getExe pkgs.jq} 'if has("plugins") then .plugins |= map(select(startswith("file://") | not)) else . end | if ((.plugins // []) | length) == 0 then del(.plugins) else . end' "$1" > "$2"
      '';

      # On the host, Home Manager passes the CLI/TUI settings (theme, tabs, alerts) through this
      # variable (programs.opencode.mutableSettings); the guest only gets what sandbox.env sets.
      cliSettings = builtins.toJSON (
        {
          "$schema" = "https://opencode.ai/v2/cli.json";
        }
        // hmArgs.config.programs.opencode.cli
      );

      # Pinned to the revisions of this flake, so the guest runs the same OpenCode as the host.
      nixpkgsRef = "github:NixOS/nixpkgs/${inputs.nixpkgs.rev}";
      llmAgentsRef = "github:numtide/llm-agents.nix/${inputs.llm-agents.rev}";

      # Runs once, as the user, after workmux's own provisioning. workmux installs Nix only for
      # flake.nix or devbox.json projects, and `toolchain` is off, so it is installed here (same
      # installer call as workmux's).
      provision = ''
        set -eux
        if ! command -v nix >/dev/null 2>&1; then
          curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix | \
            sudo sh -s -- install linux --init none --no-confirm
          sudo chown -R "$(id -u):$(id -g)" /nix
        fi
        . /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh

        mkdir -p "$HOME/.local/bin" "$HOME/.local/share/workmux-tools"
        # ~/.local/bin comes before /usr/bin on the PATH workmux gives the agent, so the git here
        # (2.54 or later, as the signoff hook needs) wins over Debian's.
        # install_tool <name> <flake ref> [binary...]: links bin/<name>, or the listed binaries.
        build_tool() {
          nix build \
            --extra-substituters https://cache.numtide.com \
            --extra-trusted-public-keys niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g= \
            --out-link "$HOME/.local/share/workmux-tools/$1" "$2"
        }
        install_tool() {
          name=$1
          ref=$2
          shift 2
          build_tool "$name" "$ref"
          [ "$#" -gt 0 ] || set -- "$name"
          for bin in "$@"; do
            ln -sf "$HOME/.local/share/workmux-tools/$name/bin/$bin" "$HOME/.local/bin/$bin"
          done
        }
        install_tool git ${nixpkgsRef}#git
        install_tool devenv ${nixpkgsRef}#devenv
        install_tool opencode2 ${llmAgentsRef}#opencode2
        # npx runs the Slack MCP server.
        install_tool nodejs ${nixpkgsRef}#nodejs node npm npx
        # direnv and nix-direnv, as on the host: guest/agent-start loads the project's .envrc.
        install_tool direnv ${nixpkgsRef}#direnv
        build_tool nix-direnv ${nixpkgsRef}#nix-direnv

        # gh and glab read the restricted agent tokens that the host passes as AGENT_*_TOKEN. The
        # wrappers map them onto the names the tools read, so GH_TOKEN and GITLAB_TOKEN exist only
        # for these two commands. glab takes GITLAB_HOST from the environment as it is.
        build_tool gh ${nixpkgsRef}#gh
        build_tool glab ${nixpkgsRef}#glab
        cat > "$HOME/.local/bin/gh" <<'EOF'
        #!/bin/sh
        [ -z "$AGENT_GITHUB_TOKEN" ] || export GH_TOKEN="$AGENT_GITHUB_TOKEN" GITHUB_TOKEN="$AGENT_GITHUB_TOKEN"
        exec "$HOME/.local/share/workmux-tools/gh/bin/gh" "$@"
        EOF
        cat > "$HOME/.local/bin/glab" <<'EOF'
        #!/bin/sh
        [ -z "$AGENT_GITLAB_TOKEN" ] || export GITLAB_TOKEN="$AGENT_GITLAB_TOKEN"
        exec "$HOME/.local/share/workmux-tools/glab/bin/glab" "$@"
        EOF
        chmod +x "$HOME/.local/bin/gh" "$HOME/.local/bin/glab"

        # OPENCODE_DB points here: a database per VM, never shared with the host or another VM.
        sudo install -d -o "$(id -u)" -g "$(id -g)" /var/lib/opencode

        # The OpenAI login that the launcher (opencode-sandboxing) staged for this launch. It goes
        # into the database this VM will use, and the file is removed either way. A failure must not
        # stop the provisioning: sign in with /connect instead.
        seed="$HOME/.local/share/opencode/openai-seed.json"
        if [ -s "$seed" ]; then
          OPENCODE_DB=/var/lib/opencode/opencode.db OPENCODE_CONFIG_DIR="$(mktemp -d)" \
            "$HOME/.local/bin/opencode2" --standalone auth import "$seed" \
            || echo "workmux-sandbox: the OpenAI login could not be imported, sign in with /connect" >&2
          rm -f "$seed"
        fi

        # The model picker's favourites and recent models, as the last switch copied them from the
        # host. The guest home is on the VM disk, so a new VM would start with an empty list.
        if [ -f ${guestDir}/model.json ]; then
          install -D -m 0644 ${guestDir}/model.json "$HOME/.local/state/opencode/model.json"
        fi
      '';

      # `workmux sandbox agent`, preceded by exporting the host's OpenAI login (ChatGPT OAuth) for
      # the VM provisioning, which cannot reach the host. The file sits in the guest's data dir
      # (writable, so provisioning can delete it after importing) and is removed when this command
      # ends. For that time a VM can read it, also one that already exists and never imports it.
      openaiSeed = "${guestOpencodeData}/openai-seed.json";
      launcher = pkgs.writeShellApplication {
        name = "opencode-sandboxing";
        text = ''
          seed=${openaiSeed}
          trap 'rm -f "$seed" "$seed.tmp"' EXIT
          trap 'exit 1' HUP INT TERM
          if [ -d "${guestOpencodeData}" ]; then
            (umask 077 && opencode2 --standalone auth export openai >"$seed.tmp" 2>/dev/null) || true
            if grep -q '"openai"' "$seed.tmp" 2>/dev/null; then
              mv "$seed.tmp" "$seed"
            fi
          fi
          workmux sandbox agent "$@"
        '';
      };
    in
    {
      home.packages = [
        pkgs.lima
        launcher
      ];

      # Read from sops at login, like the other secrets, so no value reaches the Nix store.
      home.sessionVariables = lib.mapAttrs (
        _: secret: "$(cat ${hmArgs.config.sops.secrets.${secret}.path})"
      ) agentTokens;

      # Lima merges this over every instance and applies it on each `limactl start`, so a running VM
      # needs `limactl stop` once. The instance's hostagent keeps the forward on its ssh master: the
      # host's agent socket shows up at `guestAgentSocket`. JSON is YAML, and it quotes the paths.
      # The file always exists, only its text depends on `hostAgentSocket`: a condition on the file
      # itself would make `home.file` read `home.sessionVariables`, which Home Manager's OpenCode
      # module builds from `home.file` (infinite recursion).
      home.file.".lima/_config/override.yaml".text =
        if hostAgentSocket == null then
          "{}"
        else
          builtins.toJSON {
            portForwards = [
              {
                guestSocket = guestAgentSocket;
                hostSocket = hostAgentSocket;
                reverse = true;
              }
            ];
          };

      programs.workmux.settings = {
        agent = "opencode-sandboxing";
        agents.opencode-sandboxing = {
          # `type` makes workmux treat the wrapper script like OpenCode (prompt flag, status).
          type = "opencode";
          command = "${guestDir}/agent-start";
        };
        sandbox = {
          enabled = true;
          backend = "lima";
          toolchain = "off";
          # Names only: the values come from the environment workmux runs in.
          env_passthrough = [
            config.flake.meta.aiProviders.lumo.apiKeyEnv
          ]
          ++ secretVars
          ++ lib.attrNames agentTokens;
          env = {
            GIT_CONFIG_GLOBAL = "${guestDir}/gitconfig";
            DIRENV_CONFIG = "${guestDir}/direnv";
            OPENCODE_CONFIG_DIR = guestOpencodeConfig;
            OPENCODE_CONFIG = "${guestOpencodeConfig}/opencode.json";
            OPENCODE_CLI_CONFIG_CONTENT = cliSettings;
            OPENCODE_DB = "/var/lib/opencode/opencode.db";
            # The notifier reads ~/.config/opencode/opencode-notifier.json, the read-only host mount
            # in the guest, where the file is a dangling link. This variable points it at the copy.
            OPENCODE_NOTIFIER_CONFIG_PATH = "${guestOpencodeConfig}/opencode-notifier.json";
          }
          // lib.optionalAttrs (hostVars ? OPENVIKING_URL) { inherit (hostVars) OPENVIKING_URL; }
          // lib.optionalAttrs (hostAgentSocket != null) { SSH_AUTH_SOCK = guestAgentSocket; };
          agent_config_dir = guestOpencodeData;
          extra_mounts = [
            guestDir
            {
              host_path = guestOpencodeConfig;
              writable = true;
            }
          ];
          lima = {
            isolation = "project";
            # Lima mounts the repository read-write, so the guest can write .git (hooks, config).
            accept_reduced_git_metadata_isolation = true;
            inherit provision;
          };
        };
      };

      # After linkGeneration: the skills and plugins are copied from the links it just made.
      home.activation.workmuxGuestFiles =
        inputs.home-manager.lib.hm.dag.entryAfter [ "linkGeneration" ]
          ''
            run mkdir -p ${guestDir} ${guestOpencodeConfig} ${guestOpencodeData}
            run install -m 0644 ${guestGitconfig} ${guestDir}/gitconfig
            run install -m 0755 ${guestSignoffHook} ${guestDir}/signoff-hook
            run install -m 0755 ${agentStart} ${guestDir}/agent-start
            run install -D -m 0644 ${guestDirenvToml} ${guestDir}/direnv/direnv.toml
            run install -D -m 0644 ${guestDirenvrc} ${guestDir}/direnv/direnvrc
            # The public signing key is a sops secret (a link to the decrypted file). sops-nix decrypts
            # in the background on macOS, so it can be missing on the first switch: switch again.
            run cp -fL ${hmArgs.config.home.homeDirectory}/.ssh/git_signature.pub ${guestDir}/git_signature.pub \
              || echo "workmux-sandbox: ~/.ssh/git_signature.pub is not decrypted yet, so commits in the VM cannot be signed" >&2
            # Push and pull over ssh: the forges' Host blocks and the public keys they name. The file
            # is written even when empty, because git's sshCommand points at it.
            for key in ${hmArgs.config.home.homeDirectory}/.ssh/*_authorisation.pub; do
              if [ -e "$key" ]; then run cp -fL "$key" ${guestDir}/; fi
            done
            run ${guestSshConfig} ${guestDir}/ssh_config ${
              lib.concatMapStringsSep " " (name: hmArgs.config.sops.templates.${name}.path) forgeSshTemplates
            }

            # OpenCode config dir of the guest. Store files are read-only, so the copies are made
            # writable again, or the next switch could not replace them.
            run install -m 0644 ${guestOpencodeJson} ${guestOpencodeConfig}/opencode.json
            run install -m 0644 ${
              hmArgs.config.xdg.configFile."opencode/AGENTS.md".source
            } ${guestOpencodeConfig}/AGENTS.md
            ${lib.optionalString (hmArgs.config.xdg.configFile ? "opencode/opencode-notifier.json") ''
              run install -m 0644 ${
                hmArgs.config.xdg.configFile."opencode/opencode-notifier.json".source
              } ${guestOpencodeConfig}/opencode-notifier.json
            ''}
            if [ -f ${hostOpencodeConfig}/cli.json ]; then
              run ${guestCliJson} ${hostOpencodeConfig}/cli.json ${guestOpencodeConfig}/cli.json \
                || echo "workmux-sandbox: ${hostOpencodeConfig}/cli.json is not valid JSON, so the VM keeps its old cli.json" >&2
            fi
            run chmod -R u+w ${guestOpencodeConfig}/skills ${guestOpencodeConfig}/plugins 2>/dev/null || true
            run rm -rf ${guestOpencodeConfig}/skills ${guestOpencodeConfig}/plugins
            run mkdir -p ${guestOpencodeConfig}/skills ${guestOpencodeConfig}/plugins
            # Links that point nowhere are skipped.
            for d in ${hostOpencodeConfig}/skills/*; do
              if [ -e "$d" ]; then run cp -RL "$d" ${guestOpencodeConfig}/skills/; fi
            done
            # Only workmux's status plugin: the other plugins in there talk to host apps.
            if [ -e ${hostOpencodeConfig}/plugins/workmux-status ]; then
              run cp -RL ${hostOpencodeConfig}/plugins/workmux-status ${guestOpencodeConfig}/plugins/
            fi
                run chmod -R u+w ${guestOpencodeConfig}/skills ${guestOpencodeConfig}/plugins

            ${lib.optionalString (hostMcp ? quark) ''
              if [ -d ${hmArgs.config.home.homeDirectory}/.quark-mcp ]; then
                run ${lib.getExe pkgs.rsync} -a --delete --exclude .DS_Store ${hmArgs.config.home.homeDirectory}/.quark-mcp/ ${quarkApp}/
              fi
              if [ -f ${hostQuarkInstructions} ]; then
                run install -m 0600 ${hostQuarkInstructions} ${guestOpencodeConfig}/quark-instructions.md
              fi
            ''}

            ${lib.optionalString (hostMcp ? slack) ''
              run mkdir -p ${slackSeed}
              for f in ${lib.concatStringsSep " " slackCaches}; do
                if [ -f ${hmArgs.config.xdg.stateHome}/opencode/slack-mcp/$f ]; then
                  run install -m 0600 ${hmArgs.config.xdg.stateHome}/opencode/slack-mcp/$f ${slackSeed}/$f
                fi
              done
            ''}

            if [ -f ${hmArgs.config.xdg.stateHome}/opencode/model.json ]; then
              run install -m 0644 ${hmArgs.config.xdg.stateHome}/opencode/model.json ${guestDir}/model.json
            fi

            # Provider logins. OpenCode 2 keeps them in the `credential` table of its database, and
            # imports auth.json only once, when it creates that database. So this copy reaches VMs
            # created after a switch; a VM whose database already exists needs `auth export` and
            # `auth import` (WORKFLOW.md). Static API keys only, so two copies cannot invalidate each
            # other the way rotating OAuth refresh tokens would.
            if [ -f ${hmArgs.config.xdg.dataHome}/opencode/auth.json ]; then
              run install -m 0600 ${hmArgs.config.xdg.dataHome}/opencode/auth.json ${guestOpencodeData}/auth.json
            fi
          '';
    };
}
