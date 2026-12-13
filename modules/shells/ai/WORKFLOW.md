# Feature workflow

How to implement a feature with the `main` agent, the nono sandbox and workmux.

Agents: `main` (default, the only primary agent) and the built-in `explore` subagent for broad searches.
In the anthropic profile, Jira and Confluence go through the `lumo` subagent (`models.nix`): it reads both and writes Jira (create/edit, comments, transitions, links) only when asked. Slack goes through `lumo` too (reads, and posts to the configured channels only when asked). `atlassian_*` and `slack_*` are denied by default (`atlassian.nix`, `slack.nix`) and only `lumo` opts back in with an ask rule.
Definitions: `agents.nix` and `agents/main.md`. Sandbox and git guard: `sandbox/` (`sandbox/git-broker.nix`).

## Before starting

- Create the feature branch yourself. The sandbox allows `git switch -c` and `git checkout -b`, and the git broker does not restrict which branch it updates.
- Run `opencode` in the project. Under `~/GitHub`, `~/GitLab` or the workmux worktrees it attaches to the sandboxed shared service (see "Shared OpenCode service"); elsewhere it starts a per-session sandbox. `opencode-unsandboxed` skips the sandbox (a private server, no pairing).

## 1. Work

- Describe the change. `main` reads the code (`explore` for anything broad) and classifies it as simple or complex.
- Complex work (ambiguous requirements, several modules, API, schema or data-model changes, migrations): `main` asks a few focused questions with the question tool, each with a recommended option, and writes a short plan before it edits. Planning is a habit, not a gate: `main` can edit from the first message.
- It implements the change, runs the narrowest check after each edit, then the checks CI would run. It does not weaken tests.
- For changes that touch auth, secrets, untrusted input, network exposure, process or file execution, crypto, dependencies, or CI and infra, it reviews the diff for those classes of issue before it reports.
- It reports what changed, the commands and their results, and what it could not verify.
- Shell for `main`: outside the sandbox every command asks, except the global allow list (`ls`, `cat`, `grep`, `git status`, `git diff`, `git log`, `git show`, `git blame`, `git ls-files`, `git rev-parse`, `git branch --show-current`, `git add`) and `git commit`, which the agent rules allow. Inside the sandbox, shell asks are relaxed to allow and nono is the boundary. The hard denies (`gh pr merge`, `npm publish`) still apply in both modes. `git push` is not denied: unsandboxed it asks like any other shell command; in the sandbox (per-session and shared service) it runs without a prompt.

## 2. Worktree (only when you ask)

- Ask `main` for a worktree. It runs `workmux add <branch> -b`. Unsandboxed OpenCode asks for that shell call (`agents.nix`); the sandbox relaxes the ask. If the call fails, run the same command yourself in an unsandboxed pane. `--headless` is not used: workmux rejects prompt options with it.
- To hand over a plan, write it to `~/.local/state/opencode/plan/<file>.md`, where `<file>` is the branch name with `/` replaced by `-`, and add `-P <that path>` to the command. The new session then implements the plan.
- The worktree goes under `~/.local/state/workmux/worktrees/<project>`.
- Explicit denies still apply. Git writes go through the broker, which does not restrict which refs a worktree's branch can move.

Panes run the agent through the named workmux agent `opencode-sandboxed` (the same `opencode-client` as the `opencode` alias, attached to the shared service), because shell aliases are not available in panes.

## 3. Commit and ship

- Ask `main` to commit. It runs `git add` and `git commit`. Commits inside the sandbox are not prompted; they are signed as you, so only ask for a commit when you want one.
- Review the diff yourself.
- From an unsandboxed pane, run `workmux merge --squash` or open a PR, then push.
- Merges and `npm publish` are denied for the agent. In the sandbox `git push` runs without a prompt (see the broker notes below), so the agent pushes only when you ask.

## Shared OpenCode service (laptop and phone)

One OpenCode server runs inside nono (`sandbox/opencode.nix`, harness `opencode-service`), started by the launchd agent `org.nix-community.home.opencode-service` (`RunAtLoad`, `KeepAlive`). The laptop clients and the phone attach to it, so every client shows the same sessions live and every tool call runs inside the sandbox. OpenCode only pairs a phone with this kind of managed service (`--standalone` has no pairing).

- Clients: the `opencode` alias and the workmux agent `opencode-sandboxed` run `opencode-client`. Inside `programs.nono.trustedRoots` (`~/GitHub`, `~/GitLab`, the workmux worktrees) it runs `opencode2 --server <url>`, with the URL and password read from `$XDG_STATE_HOME/opencode/service.json` (the password goes in `OPENCODE_PASSWORD`, never in argv). If the service is down it says how to start it and exits: it never lets OpenCode auto-start a service, because that one would run outside the sandbox. Outside the trusted roots it starts the per-session sandbox (`opencode-standalone`, a private `--standalone` server, unchanged), because the service cannot write there. It refuses to start in `$HOME` or `/`, where `--allow-cwd` would grant the whole directory.
- `opencode-unsandboxed` is `opencode2 --standalone`: a private server outside nono, no pairing. `opencode-standalone` is the per-session sandbox.
- Scope: the service writes only the trusted roots and its own state folders. A phone session started in a directory outside them gets permission errors on write; that is the intended boundary.
- Config: `$XDG_STATE_HOME/opencode/service-config` (generated like `sandbox-config`, and also write-denied to the session) holds the relaxed permissions, links `~/.config/opencode/service.json` (password and settings: the service never writes it, so create the password once with `opencode2 service get password >/dev/null` in a terminal outside the sandbox before the first start: it creates one when none is saved and keeps an existing one; `opencode2 service set` needs a key and a value), and sets `shell` to a direnv wrapper, so tool shells get each project's `.envrc` (only when it is already allowed; direnv's state is read-only there). Unlike the per-session sandbox, project config stays on: each checkout's `AGENTS.md`, skills and `opencode.json` load, and there are no `WM_TOPLEVEL` entries.
- Approvals: no command policy has an `approve` rule, so the service's missing terminal does not matter. `git push`, `glab mr approve` and `gh pr review` run without a prompt in every sandbox. Deny rules, the `policies` hard denies and the glab blocks stay.
- Writes to `opencode.json`, `opencode.jsonc` and `.opencode/` are denied everywhere (Seatbelt, next to `.claude` and `.mcp.json`), so a session cannot plant config that the service, or a TUI plugin in your terminal, loads later.
- Environment: launchd's PATH has no nix profiles, so the runner starts nono through `zsh -c`, which reads `/etc/zshenv` and `~/.zshenv`: nix-darwin's PATH and `NIX_*` variables, and Home Manager's session variables (`SSH_AUTH_SOCK` for the git broker, the API keys). The guard variables zsh sets there also stop the tool shells from resetting the PATH that nono prefixes with its command shims (`git`, `glab`, `workmux`); the direnv wrapper puts those shims back in front after a project's `.envrc` loads. nono's `deny_vars` still strips tokens and passwords from the sandboxed children.
- Which sandbox am I in (run in a session, e.g. with `!`): `echo "cfg=$OPENCODE_CONFIG_DIR project_config_off=$OPENCODE_DISABLE_PROJECT_CONFIG nono=${NONO_CAP_FILE:+yes}"`. The shared service ends in `/service-config` with `nono=yes` and no `project_config_off`; the per-session sandbox ends in `/sandbox-config` with `project_config_off=1`; unsandboxed has no `OPENCODE_CONFIG_DIR` and no `nono`. A write outside the workdirs (`touch ~/x`) fails with `Operation not permitted` in both sandboxes. From a terminal, `opencode2 service status` shows the service URL and pid.
- Pairing: the service binds `127.0.0.1` by default, which a phone cannot reach. For the phone on your LAN, run `opencode2 service set hostname 0.0.0.0` once (it restarts the service; launchd brings it back), only on a network you trust: the service then listens on every interface, behind the password. Then run `opencode2 pair` in a terminal; the link works once and expires after 5 minutes, and the phone connection lasts 30 days. Keep `remote` off (`opencode2 service get`): remote access exposes a relaxed, wide-grant agent to whoever holds the password.
- Operating: logs are in `$XDG_STATE_HOME/opencode-service/`. `opencode2 service stop` (or `service set ...`) stops the service and launchd starts it again within about ten seconds; running agent work is cancelled. Do not run `opencode2 service start` or `restart`: they start an unsandboxed service. To keep it off, `launchctl bootout gui/$(id -u)/org.nix-community.home.opencode-service`.
- Cutover from an older unsandboxed service: switch, then run `opencode2 service stop`. The sandboxed one is already retrying (it exits at once while another service answers) and takes over. Check with `opencode2 service status`. The password and settings stay in `service.json`, so the phone should reconnect; if not, pair again. Skipped on purpose: a client that auto-starts an unsandboxed service in the seconds while the sandboxed one restarts.
- Residual risks (accepted):
  - The write grant covers every project, including this flake, so a prompt-injected session can edit the sandbox definitions (applied at your next switch). Review flake diffs before every switch.
  - The session can read `service.json` (the password), because the service's own profile reads its config dir.
  - A checkout's own plugin with a TUI part runs in your unsandboxed terminal client (the TUI runs no agent tools; its plugins do run).
  - Push and MR approval are not prompted (in any sandbox), so a prompt-injected session can push to any remote the ssh agent reaches and approve MRs as the agent account.
- Not verified at runtime: nono under launchd without a terminal; that `open_port_range` covers inbound LAN traffic on the service port (the service listens on `0.0.0.0` only after `service set hostname 0.0.0.0`; if the phone cannot connect, add `network.open_port = [ <port> ]` to the service profile); `workmux add` from a service session (no pane, so the zellij environment is missing); whether `opencode-notifier` has a TUI part (if it only runs in the server there is no tty for Ghostty notifications); the direnv wrapper on the monorepo.

## GitLab (glab through the nono broker)

Inside the sandbox, `glab` runs through a command edge of the broker (`gitlab.nix`, `commands.glab`). The GitLab token is kept out of the agent's environment and files; it is only in the environment of the glab child process the broker starts. That child gets `HOME` set to the glab state dir, so it does not inherit the session's `HOME`. Outside the sandbox (unsandboxed agents) glab uses your own token with no argv policy.

- Token: `gitlab/agent_api_token`, an api-scope personal access token. Create it in GitLab and add it to `secrets/users/aaccardo.yaml` with sops before switching. Host: `gitlab/host` (sops). The old `gitlab/agent_token` (read_api) is no longer used.
- Default deny, with an allowlist. Reads run without a prompt: `mr view|list|diff|issues|approvers`, `issue view|list`, `ci status|list|get|trace`, `repo view`, `release view|list`, and the exact `--version` and `version`.
- Writes: `mr create|update|note|approve`, `issue create|update|note` run without a prompt. `mr update` can set assignees and reviewers. The glab child has no tty, so it cannot prompt; `NO_PROMPT` keeps it from waiting.
- `api` runs without a prompt, for any method (matching is literal argv, so it cannot be limited to GET). It reaches merge, close and delete with the api-scope token, bypassing their denies; the agent instructions tell it not to. Accepted.
- Denied: merge, delete, close, auth and config. `ci view` is not allowed (interactive TUI with run, retry and cancel keys).
- Limits:
  - Matching is literal argv. The subcommand must come first, so `glab -R x mr view` is denied, and `--flag=value` forms are not normalized.
  - The token has api scope, so this is a guard, not a boundary: a write runs with the full token.
  - merge and close are still reachable through GitLab quick actions in a note or description (a line starting with `/`).
- Security review findings (not fixed here):
  - The token sits in the glab child's environment. Same-user processes may be able to read it on macOS (`ps -E`). Not verified under nono's Seatbelt. Hardening option: a command-scoped nono `proxy` credential with an `endpoint_policy` (token never in the child env, HTTP-level allowlist). That needs glab pointed at the loopback proxy.
  - `-R` accepts a full URL, so a read could target another host if `network.allow_domain` is not enforced for the edge. Test after switching: `glab mr list -R https://example.com/a/b` must fail.
  - The `workmux` edge (`workmux.nix`, `invocation_policy.default = "allow"`, zellij socket, shell asks relaxed in the sandbox) may let the session run commands unsandboxed (`workmux run`, `send`, `add -a`; not verified in this fork). If true, it undermines the token hiding. Follow-up: restrict that edge.
- Cleanup before switching: remove `gitlab.agent_token` from sops and revoke the old read_api token in GitLab. Remove any MCP OAuth token left under `$XDG_DATA_HOME/opencode` (`opencode mcp auth gitlab` for the old MCP).
- NOT VERIFIED:
  - That glab runs at all through the broker, and that Go TLS works in a macOS command sandbox.
  - That `network.allow_domain` on the glab edge restricts it to the GitLab host.
  - That glab reads and writes only `GLAB_CONFIG_DIR` (`opencode-glab`) and does not probe the keyring.
  - That `NO_PROMPT` stops every prompt.
  - That a direct exec of glab's store path from the session is denied. nono denies it by default because `allow_direct_exec_bypass` is not set, and `deny_direct_exec_bypass` is not set for glab (it conflicts with git-broker's list). The nono 0.80.0 binary has the message, not tested at runtime.

## Claude Code

Claude Code runs in the same nono sandbox (`sandbox/claude-code.nix`; the shared profile skeleton is in `sandbox/default.nix`).

- `claude` is the sandboxed alias; `claude-unsandboxed` skips the sandbox. It uses the pinned dir `$XDG_STATE_HOME/claude-code`, which Home Manager exports as `CLAUDE_CONFIG_DIR` in every shell (`programs.claude-code.configDir`). There is no override. Aliases only exist in interactive shells, so scripts cannot reach the sandboxed entry point.
- Auth comes from the sops secret `ai/claude_api_key`, injected as `CLAUDE_CODE_OAUTH_TOKEN`. Create it with `claude setup-token` and add the key to `secrets/users/aaccardo.yaml` with sops.
- Config is isolated in `$XDG_STATE_HOME/claude-code-sandbox` (`CLAUDE_CONFIG_DIR` inside the sandbox), a writable dir separate from the pinned `$XDG_STATE_HOME/claude-code`. The sandbox has no grant on the pinned dir. A plain `claude` outside the alias (scripts, IDE) uses the pinned dir with its strict settings; nothing outside the sandbox dir bypasses prompts.
- Sandboxed sessions cannot write `.claude/` or `.mcp.json` anywhere in a project, or any `.claude` path (Seatbelt deny in the shared profile, `unsafe_macos_seatbelt_rules`; the OpenCode profile has it too). Reads still work. So a planted project hook or MCP server cannot run later in `claude-unsandboxed`.
- The sandbox dir's `settings.json` is the pinned one plus `permissions.defaultMode: bypassPermissions`, so bypass applies only to the sandboxed claude. `CLAUDE.md` and the generated MCP plugin (`hm`) are the same files as the pinned dir, linked from the store.
- The write-tool deny list for the Atlassian MCP lives in that `settings.json`. Home Manager restores a replaced link at the next switch (`backupFileExtension = "hm.old"`; activation can fail if a `.hm.old` file already exists). Files the session adds (plugins, skills, `.claude.json` mcpServers) are never removed.
- Residual: inside the sandbox dir the session can replace its own `settings.json` (dropping the deny list for later sandboxed runs) or add its own MCP plugin. Treat the Atlassian and OpenViking denies there as guards against mistakes, not as a boundary. Hardening (write grants limited to subdirs) is a follow-up.
- Only the binary is sandboxed: `main` and its `explore` subagent stay OpenCode-only.
- Residual risk: the session holds `CLAUDE_CODE_OAUTH_TOKEN` in its environment, visible to every child process. It is a long-lived token; rotate it if leaked.

## OpenViking

OpenViking is a context database (`viking://` URIs), `openviking.nix`. Both OpenCode and Claude Code get it, inside and outside the sandbox.

- OpenCode uses the pinned npm plugin `@openviking/opencode-plugin@2026.10.26-2` (`plugins` in the OpenCode settings, the v2 key). The plugin registers a local stdio MCP named `openviking`, so tool names stay `openviking_*`. The pin is on purpose: bump it by hand after reading the changes.
- Claude Code still uses the remote MCP over Streamable HTTP, with `${OPENVIKING_API_KEY}` expanded by Claude itself.
- The key is `ai/openviking_api_key` in the sops file. It never reaches the Nix store or a generated config as a literal.
- Environment: `OPENVIKING_API_KEY` (secret) and `OPENVIKING_URL` (the base URL, not secret; the plugin and the Claude MCP append `/mcp`). The sandbox gets both from `programs.nono.env`, shared by both profiles. Unsandboxed, `home.sessionVariables` sets the key to `$(cat <sops path>)`, evaluated at login, and the URL as a plain value. After the first switch, log in again. The shared OpenCode service keeps the environment it started with, so run `opencode2 service stop` after the switch (launchd restarts it). The key is then in the environment of every unsandboxed process of the login session.
- Prompts: every `openviking_*` call is allowed in OpenCode, in and outside the sandbox (`permissions` in `openviking.nix`). The agent instructions say to call `remember` and the other write tools only when you ask. Sandboxed Claude does not prompt (`bypassPermissions`); unsandboxed Claude keeps its default prompts.
- No deny rules: the write tools (`write`, `edit`, `add_resource`, `add_skill`, `forget`, `set_acl`, `cancel_watch`) are allowed like the reads.
- Capture and recall are on (the plugin's defaults). The plugin sends sessions to the server, tool output included, through the session API, and it injects recalled memories into prompts as hidden context. These do not go through MCP tools.
- Inside the sandbox the session holds the full API key (`OPENVIKING_API_KEY`) and shell is allowed, so nothing limits it to read + remember. A server-side key scoped to read + remember would.
- Unsandboxed Claude (`claude-unsandboxed`, pinned dir `$XDG_STATE_HOME/claude-code`) loads the same OpenViking MCP plugin (`hm`) from the pinned `settings.json`, with no deny list.
- Residual risks:
  - The session can read `OPENVIKING_API_KEY` from its environment.
  - `remember` can store untrusted content that later sessions read.
  - The write tools run without a prompt, so a prompt-injected session can delete or re-permission shared context (`forget`, `set_acl`).
  - Transcripts, tool output included, are sent to the OpenViking server by the plugin's capture.
  - Recalled memories are injected into prompts as hidden context.
  - The npm plugin runs with access to the key. It is pinned, and a bump is manual.
  - The plugin writes logs and state to `~/.config/opencode/openviking`, which is read-only in the sandbox. Not verified whether this breaks it. If it does, point `OPENVIKING_CLI_CONFIG_FILE` at a generated JSON with `{"plugin":{"opencode":{"dataDir":"<state dir>/opencode/openviking"}}}`.
  - Sandboxed Claude Code runs with `bypassPermissions`, so its calls are not prompted.
  - The URL `/mcp` is assumed, not checked against the server.
- Not verified yet:
  - That the plugin loads on OpenCode v2 at runtime: after a service restart, the sandbox installs it from npm, and `node` is on the sandbox PATH.

## Figma (design files)

Figma's official desktop MCP is in `figma.nix`, shared through `programs.mcp` by OpenCode and Claude Code. It runs inside the Figma desktop app at `http://127.0.0.1:3845/mcp`. The server is `disabled` in OpenCode until you enable it.

- Prerequisites: the Figma desktop app, open with a Design file of a team where you have a Dev or Full seat on a paid plan. The server stops when the app closes.
- Enable it per app session with Quick Actions (⌘/ or ⌘K) > "Enable desktop MCP server". Figma's docs still describe an older Dev Mode button; Figma staff say it was replaced by "Connect to AI agent", which lists remote-server presets only. Taken from Figma forum answers, not verified here.
- No auth in the config: no OAuth, no token. The server uses the app's signed-in session.
- Unsandboxed OpenCode asks for every `figma_*` call. The sandbox allows them, as it does shell and edit (`programs.nono.relaxedActions`, applied in `sandbox/opencode.nix`). Sandboxed Claude runs with `bypassPermissions`; unsandboxed Claude keeps its default prompts.
- Sandbox: port 3845 is below the harnesses' `open_port_range` (49152-65535), so `figma.nix` adds `network.open_port = [ 3845 ]` to the opencode and claude-code profiles. nono's `open_port` is connect and bind, so a sandboxed process could also listen on 3845 while the Figma app is not running. No external host is needed for the MCP itself.
- Not verified:
  - That the grant works at runtime (nothing listened on 3845 when this was written, and the sandbox could not be tested against the app).
  - The "Local server" image setting of the Figma app returns localhost links to images; those may use another port that the sandbox blocks.
- Accepted risks:
  - The desktop server cannot write to the canvas. Per Figma's docs, `add_code_connect_map` is the only write tool, and it writes Code Connect mappings. Sandboxed agents can call it without a prompt.
  - The `figma_*` allow applies to every agent, `explore` and `main` included.

## What the sandbox enforces

- Unsandboxed OpenCode uses the strict global rules. Sandboxed OpenCode (the per-session sandbox and the shared service) loads a generated config through `OPENCODE_CONFIG_DIR`: the same config, where the asks of `programs.nono.relaxedActions` (shell, edit, `figma_*`, `atlassian_*`; see `sandbox/opencode.nix`) become allow, so nono is the boundary. The other asks stay: the quark, chrome-devtools and slack MCP asks. Deny rules and the `policies` hard denies are unchanged in both modes. The Claude Code alias runs with `bypassPermissions` from its sandbox config dir for the same reason. Do not set `session.permissions: autoaccept` in `cli.json`: it bypasses every remaining ask.
- Project config (per-session sandbox only; the shared service loads it): sandboxed OpenCode sets `OPENCODE_DISABLE_PROJECT_CONFIG`, so it ignores the checkout's `opencode.json` (permissions, MCP servers, plugins) and does not discover `AGENTS.md`. Unsandboxed OpenCode loads them. To keep the repo's agent guidance, the generated config adds `{env:WM_TOPLEVEL}/AGENTS.md`, `AGENTS.local.md`, `.agents/rules/**/*.md` to `instructions` and `{env:WM_TOPLEVEL}/.agents/skills` to `skills` (`sandbox/opencode.nix`; `WM_TOPLEVEL` is the git toplevel of the checkout or worktree). The start directory's own `.agents/skills` loads through `OPENCODE_TEST_HOME`; a skills directory in a folder between the toplevel and the start directory does not load. Accepted risk: the session can write those instruction and skill files (the sandbox does not deny them), so a prompt-injected session can plant guidance for the next session. Unsandboxed OpenCode loads the same files, and the checkout's `opencode.json` stays ignored. Not verified at runtime: that the files reach the model in a fresh session started in a subdirectory (e.g. `project/photos` in the monorepo).
- `main`'s shell is not read-only. Its only permission limits are the global shell asks and the rules in `agents.nix`. Outside the sandbox that means prompts; inside, nono is the boundary, and the shell asks are relaxed to allow.
- Writes in the session's own folder (per-session sandbox), every project under `~/GitHub` and `~/GitLab` (the nix repo included), every workmux worktree, the plan folder and a few state folders. Nothing else is writable: not the rest of `$HOME`, not the rest of the machine.
- Wide write grant (`programs.nono.trustedRoots`, set in `sandbox/default.nix`): the launcher passes each root as `--allow`, for the OpenCode harnesses and Claude Code.
- Cost of the wide grant: a prompt-injected session in one project can edit the source, `AGENTS.md` and build scripts of every other project, including this flake (the sandbox definitions, applied at your next switch). The `.git`, `.claude`, `.mcp.json` and `.workmux.yaml` write denies still apply everywhere. Review the flake diff before every switch. Not verified at runtime: that nono accepts these flags.
- Git run from inside a sibling worktree gets that worktree through `@git:toplevel`, which nono expands in the brokered command's own working directory (so it also works in the shared service). The path-based write denies (`.git`, `.claude`, `.mcp.json`, `.workmux.yaml`) apply there too. `.git` is readable but not writable by the session: nono refuses to run a brokered command in a directory the session cannot access, and workmux runs `git worktree prune` with `.git` as its working directory. The per-session launcher also exports `WM_TOPLEVEL` (`git rev-parse --show-toplevel`, `/var/empty` outside a git repo), granted read-write in the standalone harness, so a session started in a subdirectory outside the trusted roots can still write the checkout root, where `workmux merge` runs `git switch main`.
- The session itself has no zellij socket. The brokered `workmux` command does have it (`workmux.nix`), so an approved `workmux add` can open a tab. The zellij server runs outside the sandbox, so that tab, the agent in it, hooks and pane commands from `.workmux.yaml` are started unsandboxed. A prompt-injected session can run commands outside the sandbox through an approved workmux call, so read the command before you approve it.
- `open`, `dashboard` and `sidebar` are not part of this flow and are not verified in the sandbox.
- Git writes go through a broker. The session's git edge denies the `config` subcommand and the argv token `-c`, and denies writes to `.git/config`, `.git/hooks` and linked-worktree config and hooks. Accepted gap: `--git-dir`, `-C` and `--config-env` are not denied, so they can point git at another repo or config. The workmux edge has no path denies: it may write `.git/config`, hooks and protected project files. Neither edge restricts ref updates.
- Git hooks: brokered git runs none (`core.hooksPath=/var/empty` in the broker's environment, which the agent cannot change), because a hook there would get the broker sandbox's PATH, caches and exec grants, not the project's. In the shared service the direnv shell puts a `git` wrapper (`gitPreCommit`, `sandbox/opencode.nix`) before nono's git shim. On `git commit` it runs the repo's `pre-commit` hook in the session, then hands the commit to the broker, so the signer prompt only comes after the hook passed. `-n`, `--no-verify` and `--dry-run` skip the hook, `commit -a` runs `git add -u` first, and `-c` overrides are dropped from the git calls a hook makes (the session edge denies `-c`; lint-staged uses it). The hook is found through `core.hooksPath` in the repo's own config. Not covered: other hooks (`commit-msg`, `pre-push`), commits made by workmux, a `core.hooksPath` set only in the global git config, and the standalone and Claude Code lanes, which have no wrapper and so run no hooks.
- Network: all domains are allowed through the nono proxy on purpose (`allow_domain = [ "*" ]`). A domain list is not a secret boundary. A prompt-injected session can send any secret it holds in the sandbox anywhere, e.g. `OPENVIKING_API_KEY` (set through `set_vars`, which bypasses `deny_vars`).
- `main`'s `worktree`, `merge`, `coordinator` and `open-pr` skills are denied (`agents.nix`): merge is your decision, `open-pr` needs `gh`, and `worktree` and `coordinator` dispatch other agents. `main` calls the `workmux` CLI directly.

## Known gaps

- Verified from the sandbox (2026-11-02): `workmux add`, `merge` (including `git switch main`) and `remove -f` work when the session starts at the repo root. In a session started in `project/calendar/web`, `merge` failed with `Unable to create .git/index.lock`, and `post_create` was ruled out as the cause. The likely cause is the session's write grant not covering the repo root, so the launcher now grants `WM_TOPLEVEL`. Not yet verified from a subdirectory session; if it still fails there, start at the repo root. `merge` leaves the main checkout on the target branch, and its scheduled cleanup does not finish in the sandbox: run `workmux remove -f <name>` afterwards.
- Not verified: `git worktree` under the broker, and whether workmux stores metadata via `git config` (denied on the session's git edge; the workmux edge allows it).
- Not verified at runtime: the zellij socket regex, `ZELLIJ*` env passing, and `-b -P` prompt delivery. To test, run `workmux list`, then `workmux add t -b` from the sandboxed session. If it fails, check `log stream --predicate 'sender == "Sandbox"'`.
- Not verified at runtime: `git push` over SSH from the sandbox (ssh edge in `sandbox/git-broker.nix`: `commands.ssh`, `network.allow_all`, ssh-agent credential, read of `~/.ssh`). The session git edges allow push; the workmux edge still denies it. The ssh edge is callable only by git, so any git invocation from the session (fetch included) can now use the agent and network over SSH.
- Not verified at runtime: the `from.gh` git edge (`sandbox/git-broker.nix`) (`gh pr create --head <branch> --base <branch>` needs nono to accept a `gh` to `git` call), and `gh run view --log` with its cache under `opencode-gh/cache`.
- By design, inside the sandbox: `git worktree` and OpenCode's `worktree_create`/`worktree_remove` tools are blocked (use `workmux add|remove`). `git branch -D` deletes the branch but warns that it cannot write `.git/config` (the stale `branch.<name>` section stays; harmless).
- Git hooks (`gitPreCommit`): checked in the session before the broker change was switched in, with the wrapper first on PATH and the old broker behind it: `rev-parse` through the real nono shim, reading `.git/config` and running husky's `pre-commit` (lint-staged, knip) all work in `proton/clients`, and a stub shim showed the argument handling. Not verified at runtime: that nono treats the wrapper's `git` call as the `session` caller; a real signed commit with `core.hooksPath=/var/empty` active in the broker; prek's hook (the session must be able to write `~/.cache/prek`); a linked worktree's config being readable by the session.
- The workmux edge may write only `tmp.XXXXXX` temp files in `$TMPDIR` (hooks calling `mktemp`). Do not override `TMPDIR` for `workmux`: zellij looks for its socket dir there and fails with EPERM.
- Both workmux edges (`workmux.nix`, `from.workmux` in `sandbox/git-broker.nix`) have no file denies, so `workmux add` and `remove` can copy and delete `.claude/`, `.mcp.json` and `.workmux.yaml`. Accepted: a hook planted through those edges could run unsandboxed later. Only the session and its own git edge keep the denies. Not verified at runtime.
- Not verified: whether the starship prompt runs git in a worktree the session wrote.
- Not verified: hard links to protected files bypass the path rules.
- Git broker writes (`git apply`, `checkout -- <file>`, `am`, `cherry-pick`, `worktree add` of a branch) run in the broker's sandbox and can still create `.claude/`, `.mcp.json`, `.workmux.yaml` or `.workmux.yml` in the tree. Review diffs and look for these files before running `workmux open` or `merge` unsandboxed. Accepted: not denied in the broker, because git would fail midway on repos that track these files.
- workmux finds project config by walking up the tree (`.workmux.yaml` and `.workmux.yml`). The Seatbelt rule is a speed bump, not a boundary.
- Not verified: the interactive TUI.
- A nested repo planted in a subfolder can escape the git guard, which protects only the project's own `.git`.
