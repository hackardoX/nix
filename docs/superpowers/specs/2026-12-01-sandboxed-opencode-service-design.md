# Sandboxed OpenCode service (laptop and phone on one server)

Status: approved by the user on 2026-12-01 and built in the working tree (not committed). Differences from the text below:

- The service harness, config dir, runner, launchd agent and client wrapper live in `sandbox/opencode.nix`, not in a new `opencode-service.nix`: they share the relaxed-settings code with the standalone harness.
- The approve-to-allow transformation is a harness option, `autoApprove` (`sandbox/meta.nix`, applied in `sandbox/default.nix`).
- The client is exposed as `programs.nono.opencodeClient` (`workmux.nix` uses it).
- `figma.nix` and `quark.nix` also extend the `opencode-service` harness (Figma port, quark-mcp read), because the service runs the MCP clients.

Checked without running the service: flake eval for both MacBooks; profiles rendered and queried with `nono why` (approve rules allowed only in the service, hard denies kept, write scope, `service.json` denied only in the standalone profile); the client and runner scripts under shellcheck and with stubs; the direnv wrapper with real direnv; the new Seatbelt regexes with Python `re`; `nixfmt --check`. Not checked: a build of the Home Manager generation, a switch, nono under launchd, anything the service does at runtime.

## Intent

The user pairs the OpenCode mobile app with their Mac and wants:

- the phone to see **all** sessions, and a prompt sent from the phone to appear live on the laptop, and the reverse;
- everything the agent does, from the laptop or the phone, to run inside the nono sandbox (no unsandboxed execution reachable from either);
- the agent to work smoothly in every **workdir**, meaning any folder under `~/GitHub` or `~/GitLab` (the nix repo included) and the workmux worktrees, including `git push` and `glab mr approve`, and to be unable to touch files outside that scope (the rest of `$HOME`, or the rest of the machine).

The line the user draws is "workdir or not", not "trusted or untrusted repository": everything inside a workdir is treated the same, everything outside is not writable.

## Why the current setup cannot do it

- OpenCode v2 pairing (`opencode pair`) only targets the managed background service (`opencode serve --service`). `--standalone` has no pairing.
- The sandboxed `opencode` runs `opencode2 --standalone`: a private server per session. The phone is paired with the separate, unsandboxed shared service, so phone prompts run outside nono and never show on a sandboxed laptop session. Both servers only share the SQLite database.
- Confirmed from inside the sandbox: the registration file `~/.local/state/opencode/service.json` (URL and password) was readable, and the unsandboxed service answered an API call. A sandboxed session can drive that service. Fixed already (see below), but it is part of why the unsandboxed service must not run next to the sandbox.

## Goals

1. One OpenCode service, started under nono, that is the only server for `opencode`, the workmux pane agents and the phone.
2. Laptop TUIs attach to it; sessions and messages are live on every client.
3. In the service the agent can edit, run shell, call the MCP tools, `git push` and `glab mr approve` inside the workdirs without prompts.
4. Outside the workdirs nothing is writable, except the session's own folder in the standalone fallback lane (and never `$HOME` or `/` themselves).
5. The standalone lanes keep today's behaviour, including terminal approvals for push and MR approval.
6. `opencode-unsandboxed` stays available as an explicit, private (`--standalone`) lane with no pairing.

## Non-goals

- Network egress control (the profile keeps `allow_domain = ["*"]`).
- Sandboxing the TUI client (it runs no tools; to verify).
- Scheduled jobs (`jobs.nix`): unchanged, still `--standalone` with the cwd-only grant.
- Fixing the "client auto-starts an unsandboxed service while launchd restarts the sandboxed one" race. The user chose to skip it for now.

## Anti-goals (a failure even if it works)

- Any path from the phone or the laptop client to a tool running outside nono.
- A silent fallback that starts an unsandboxed service, or that hides sessions from the phone without saying so.
- Secrets (service password, API keys) in the Nix store or in logs.
- The agent writing anywhere outside the workdirs and its own state directories (for example `$HOME`, which the fallback lane's `--allow-cwd` would grant if a session started there).

## Approaches considered

| Approach                                                                         | Verdict                                                                                                                                                                                                                                                                              |
| -------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **A. Sandboxed shared service (chosen)**                                         | One boundary around the server, so every tool (shell, edit, read, MCP, plugins) is inside nono. Needs one wide write grant, has no terminal for approvals (so the service allows them), and gives up per-session environment.                                                        |
| B. Per-call sandbox: server unsandboxed, `shell` config points at a nono wrapper | Keeps per-project scope, but built-in read/edit/write, MCP servers and plugins run unsandboxed and rely on OpenCode path rules (enforced in code, but lexical, and they do not see what a shell command does). Rejected by the user in favour of A once the wide grant was accepted. |
| C. Drop the sandbox                                                              | Cheapest, but gives the agent the user's full rights (ssh keys, sops key, tokens). Rejected.                                                                                                                                                                                         |
| D. Another sandbox (OpenShell, VM sandboxes, `srt`, agent-safehouse)             | OpenShell and the VM tools run a Linux guest and break the macOS toolchain; `srt` and safehouse are the same Seatbelt boundary with fewer features (no brokers, no approval backends). Does not fix the one-server problem. Rejected.                                                |

## Design

### 1. The service (new `sandbox/opencode-service.nix`)

- A nono harness `opencode-service` (profile `nono-opencode-service.json`, built by the existing harness machinery). Command: `opencode2 serve --service`. Upstream anticipates this: `serve --service` keeps its launch directory when a sandbox denies `$HOME`.
- A launchd agent (`launchd.agents.opencode-service`, macOS only) runs a runner script modelled on `jobs.nix`'s runner: wait for the sops-rendered profile, export `XDG_*` and `TMPDIR`, then exec the launcher. `RunAtLoad`, `KeepAlive = true`, a short `ThrottleInterval`, `WorkingDirectory` = a dedicated empty directory under `$XDG_STATE_HOME/opencode/` (the launcher passes `--allow-cwd`, so the cwd is granted; it must be harmless). Logs go to `$XDG_STATE_HOME/opencode-service/` (directory created by Home Manager, written by launchd outside the sandbox).
- Environment (my call, answers a reviewer question): the runner sources Home Manager's `hm-session-vars.sh` (`config.home.sessionVariablesPackage`) before exec, so nono sees the same variables a login shell has: `SSH_AUTH_SOCK` (the git broker's ssh-agent credential reads it from nono's own environment), `LUMO_API_KEY`, `OPENVIKING_URL` and the `$(cat <sops path>)` secrets, which that script evaluates when it runs. The runner waits for those sops files like it waits for the profile. nono's `deny_vars` (`*_TOKEN`, `*SECRET*`, `*PASSWORD*`, `SSH_AUTH_SOCK`) still strips the children's environment, as in today's interactive sandbox.
- Process model (verified in source): `serve --service` stays in the foreground until shutdown (`server-process.ts` awaits `server.shutdown`); the client's detached spawn is a separate path. If a healthy registered service already answers on the configured URL, `serve --service` returns immediately with exit 0; if another process holds the port it retries for 15 s and fails with a message. `KeepAlive = true` therefore retries during the cutover. Consequence the docs must state: `opencode2 service stop` and `service set ...` stop the service and launchd restarts it within seconds; to keep it off, run `launchctl bootout` for the agent.
- Cutover from today's unsandboxed service (manual, in `WORKFLOW.md`): run `home-manager switch`, then `opencode2 service stop` (the agent is already retrying) and wait for `opencode2 service status`. The password and settings persist in `service.json`, so the phone should reconnect; if its pairing was kept only in the old process, run `opencode2 pair` again (unverified).
- Write grants: the launcher's `programs.nono.trustedRoots` (`~/GitHub`, `~/GitLab`, `$XDG_STATE_HOME/workmux/worktrees`; already done), plus the interactive harness's state, data and cache directories. The service harness does **not** get `$WM_WORKTREES` or `$WM_TOPLEVEL` (they resolve to `/var/empty` without a git cwd).
- Environment: `OPENCODE_CONFIG_DIR` and `OPENCODE_CONFIG` point at a service config dir (below). `OPENCODE_DISABLE_PROJECT_CONFIG` and `OPENCODE_TEST_HOME` are **not** set: the server loads each checkout's `AGENTS.md`, skills and `opencode.json` itself. Reason: one process cannot have one `WM_TOPLEVEL` per session.
- Network: the existing `open_port_range` (49152-65535) covers the default port 49374. Binding `0.0.0.0` for LAN pairing is the user's `service set hostname` choice and is not verified under Seatbelt.
- Command policies: the service profile turns every `approve` rule into `allow` (section 2). Everything else (git, glab, gh, workmux brokers, their denies) is shared.
- Brokers in a service (verified in nono's source, `tool-sandbox/platform/macos.rs` `add_policy_fs`): `@git:*` tokens (`@git:toplevel`, `@git:common-dir`, `@git:worktree`) are expanded with git run in the brokered command's **live working directory**, so a `git commit` or `git push` in any project gets that project's grants, not the service's launch directory. `$WORKDIR` stays the session workdir, which for the service is the harmless empty directory. A write grant under the command's cwd is only kept as writable when the agent itself can write that path (write non-escalation); the trusted roots cover every project and worktree, so git and workmux keep write access. Brokered commands run in their own session with no controlling terminal, and the service has no terminal at all, so nono's `terminal` approval backend would deny every `approve` rule there.

### 2. Approvals in the service: allow (user's decision)

The user chose to skip an approval dialog: in the standalone lanes push and MR approval keep asking in the terminal exactly as today; in the service they are allowed.

- Only the service profile changes (through the service harness's `extra.command_policies`). For every command edge in `programs.nono.commandPolicies.commands.*.from.*.invocation_policy`, the rules listed under `approve` are appended to `allow` and `approve` is emptied. The transformation is generic, so a new approve rule added elsewhere follows the same path. `deny` rules and a command's `default` are untouched.
- Today's approve rules: `git push` (also matches `git stash push`; `git-broker.nix`, session and nested-git edges), `glab mr approve` (`gitlab.nix`), `gh pr review` (`github.nix`).
- Unchanged and still blocking: the `policies` hard denies (`gh pr merge`, `npm publish`), the glab broker's blocks (merge, delete, close, auth, config) and the git session denies.
- Consequence to accept: a prompt-injected session in the service can push to any branch or remote reachable with the user's ssh agent, and approve MRs with the agent's GitLab token (`gitlab/agent_api_token`, whose rights were not checked).

### 3. Service config dir (global config, reviewed)

The service reads its settings (`password`, `hostname`, `port`, `remote`, `cors`) from `service.json` inside `OPENCODE_CONFIG_DIR`, because `Global.config` follows that variable. So the service config dir is a Nix `linkFarm` like the interactive one, with:

- `opencode.json`: the shared settings after the same `relax` as the interactive config (shell, edit and MCP asks become allow; `external_directory` allow), **without** the `{env:WM_TOPLEVEL}` instruction and skill entries;
- links to `~/.config/opencode/{AGENTS.md, cli.json, tui.json, skills, plugins, package.json, node_modules}` as today;
- a link to `~/.config/opencode/service.json` (the user's existing settings and password). The service never writes it, because the password already exists.

The directory sits where a Seatbelt rule denies writes (the existing `opencode/sandbox-config` regex, extended to the new name).

Permissions review (the user asked for one):

- The relaxed rules are enforced by OpenCode in code (checked in the source) and are safe to relax because the whole server, including built-in read/edit/write, MCP servers and plugins, is inside nono. This is stronger than a per-call sandbox.
- The same relaxed rules now apply to phone sessions and to anyone who holds the service password. Remote access (`pair --remote`) therefore exposes a relaxed, wide-grant agent to whoever has the password and the route.
- The session can read `~/.config/opencode/service.json` (it is in the read grant, and children share the server's profile), so a prompt-injected session can read the password and the remote route and send them anywhere. Mitigation: keep `remote` off unless needed; rotate with `service set password` after any suspicion.
- `rm *` is an `ask` rule today and becomes allow through `relax` (every shell ask does). The user wants this ("as relaxed as possible"), with nono's `unlink_protection` group as the only guard.
- Remaining asks stay: slack, chrome-devtools and quark MCP calls prompt in whichever client is attached, and wait if none is.
- The `policies` hard denies (`gh pr merge`, `npm publish`) and the glab broker blocks are unchanged.
- Project config is on in the service, so a checkout's `opencode.json` (MCP servers, plugins, permissions) runs inside the service sandbox with the wide grant and the session secrets. Project config cannot override `policies`. To stop a planted `opencode.json` from later loading in the unsandboxed lane, add a Seatbelt deny for writes to `opencode.json`, `opencode.jsonc` and `.opencode/` (my call, next to the existing `.claude` and `.mcp.json` rules).

### 4. Clients (`sandbox/opencode.nix`, `workmux.nix`)

- `opencode` becomes a wrapper script. In a directory under the workdirs it reads the URL and password from the registration file (`$XDG_STATE_HOME/opencode/service.json`, with `jq`, unsandboxed) and runs `OPENCODE_PASSWORD=... opencode2 --server <url> "$@"`. It never lets OpenCode auto-start a service: if the registration is missing or the service does not answer, it prints how to start the launchd agent and exits non-zero.
- Outside the workdirs (for example `~/Documents/x`) the wrapper falls back to today's per-session `--standalone` nono launcher, unchanged, so a session never runs in a directory the service cannot write. The existing harness config stays as it is (the user's decision).
- The wrapper refuses to start when the directory is `$HOME` or `/`: the fallback lane's `--allow-cwd` would otherwise grant the whole home directory read-write, which breaks the "nothing outside the workdirs" rule. (`jobs.nix` already asserts the same for job directories.)
- A session started from the phone in a directory outside the workdirs reaches the service, which has no write grant there: its tools fail with EPERM. That is the intended boundary.
- The existing harness `opencode` (profile `nono-opencode.json`, used by `jobs.nix`) keeps its name and profile; its alias becomes `opencode-standalone` so the wrapper can own `opencode`.
- `workmux.nix`: the `opencode-sandboxed` pane agent runs the wrapper.
- `opencode-unsandboxed` becomes `opencode2 --standalone`.
- The TUI runs no agent tools (verified in source): `!` commands go to the server (`client.api.session.shell`), and the only process the TUI spawns is the user's `$VISUAL`/`$EDITOR`.
- **TUI plugins do run in the client** (verified: `tui/src/plugin/context.tsx` loads plugins from `tui.json` and from the list the server returns for the session's location). So code in a plugin with a TUI part runs unsandboxed in the user's terminal. With project config on in the service, that list includes plugins a checkout declares or ships. Accepted for the workdirs; see "Scope rule and project config" below.
- The interactive sandbox keeps denying `$XDG_STATE_HOME/opencode/service.json` and `$XDG_CONFIG_HOME/opencode/service.json` (already done). The service profile cannot deny the state one, because the service writes its registration there.

### 5. Documentation

### 5. Simplify the existing nono logic (user's question, now that the workdirs are granted)

- **Remove `WM_WORKTREES`.** The launcher's `workmux-worktrees-dir` helper, the `WM_WORKTREES` export, the `$WM_WORKTREES` allow entry in the opencode harness and the WORKFLOW text about it are redundant: `trustedRoots` already grants the whole `$XDG_STATE_HOME/workmux/worktrees` to every launched harness, not only the current project's directory. Only `default.nix` and `opencode.nix` use it (checked with grep); the claude harness does not.
- **Keep `WM_TOPLEVEL`** (helper, export, `$WM_TOPLEVEL` allow, and the `{env:WM_TOPLEVEL}` instruction and skill entries). The fallback lane runs outside the workdirs, where the checkout root is not otherwise granted (`workmux merge` from a subdirectory) and project config is still disabled. The service does not use it.
- **Keep** the git, glab, gh and workmux broker sandboxes. Command sandboxes do not inherit the session's grants, so their `@git:*` and `$XDG_STATE_HOME/workmux` write grants are still needed.
- **Keep** the Seatbelt write denies (`.git`, `.claude`, `.mcp.json`, `.workmux.yaml`, sandbox-config) and `unlink_protection`: the wide grant makes them matter more.

### 6. Documentation

`WORKFLOW.md`: replace the "`opencode` is the sandboxed wrapper" description with the service model, the two lanes, auto-allowed approvals in the service, the pairing and cutover steps, and the known gaps below.

## Already done (in the working tree)

- `sandbox/opencode.nix`: deny on `$XDG_STATE_HOME/opencode/service.json` (closes the sandbox-to-unsandboxed-service path). Committed by the user as `78f61d6`.
- `sandbox/meta.nix`, `sandbox/default.nix`: option `programs.nono.trustedRoots`, set to `~/GitHub`, `~/GitLab` and `$XDG_STATE_HOME/workmux/worktrees`; the launcher passes each as `--allow` (so the nix repo is included). Not committed.
- `WORKFLOW.md`: the write-scope lines. Not committed.
- Checked: `nix-instantiate --parse` on the edited files. Not checked: flake eval, switch, runtime.

## Scope rule and project config (decided)

The user's rule: the agent works smoothly in every workdir and cannot touch anything outside. So the trusted roots are simply the workdirs, and there is no separate "untrusted clone" category to design for.

- The service must load project config (relative `instructions` patterns only resolve per project when project discovery is on; without it they resolve against the global config dir, `config/plugin/instruction.ts`). That is what gives each project its `AGENTS.md` and skills.
- So a checkout's `opencode.json`, `.opencode/`, `.claude/` and `.agents/` load in the sandboxed service (nono bounds it), and any plugin with a TUI part is also loaded by the unsandboxed TUI client. Accepted for the workdirs. The agent cannot plant such config: Seatbelt denies writes to `opencode.json`, `opencode.jsonc` and `.opencode/`, next to the existing `.claude` and `.mcp.json` rules.
- Outside the workdirs only the standalone fallback lane runs, with project config disabled as today.
- To recheck later (the user's request): this residual risk and the relaxed permissions. Alternatives if it is reconsidered: run the client under nono too (needs the service password through a `set_vars` sops placeholder, because `deny_vars` strips `*PASSWORD*`), or turn project config off (loses per-project `AGENTS.md` and skills).

## Follow-ups (later, not in this build)

- Recheck the relaxed permissions and the project-config risk above.
- Update `.agents/skills/diagnosing-nono-sandbox/`: add `opencode-service` to the harness list and `scripts/scan-denials.sh` (its logs are under `$XDG_STATE_HOME/opencode-service/`, written by launchd, plus OpenCode's own log), note that the service profile allows approvals and has no `service.json` deny, and re-check the file references (`sandbox/opencode.nix`, `sandbox/default.nix`) after this change.

## Known regressions and unverified points (the user must check after the first switch)

- **Per-project shell environment (in scope, my call).** Today the sandboxed server inherits the terminal's environment, so direnv/devenv dev shells apply to tool shells. A launchd service has a static `PATH`, which would break node, pnpm and Bazel for the monorepo. Fix: set OpenCode's `shell` setting to a wrapper script. Contract (source `core/src/shell/select.ts`): the value must be an absolute path to an existing executable; the shell tool runs `<shell> -c <command>` for any name other than `zsh`, `cmd` or PowerShell (so do not name it `zsh`); interactive terminals use `$SHELL` and call it with no `-c`. The wrapper runs `direnv exec <cwd> /bin/zsh ...` when the directory has an `.envrc` that is already allowed (direnv's state is read-only in the sandbox, so it cannot allow one), and plain `/bin/zsh` otherwise. Built last; unverified at runtime.
- **`workmux` from agent sessions and `ZELLIJ*` variables.** The brokered `workmux` needs the zellij socket and `ZELLIJ*` environment; a shared server has no per-session pane. `workmux add` from a session may fail. The `workmux-status` plugin is designed for this model (its server part is empty: "pane-local status tracking belongs to the TUI"), so status should keep working from the client.
- **Notifications.** `opencode-notifier` is declared in `plugins`; whether it has a TUI part is unverified. If it only runs in the server there is no tty, so Ghostty notifications would stop.
- **Can nono run under launchd without a terminal** (`jobs.nix` already does it with `--silent`), and does `open_port_range` cover binding the port and, for LAN pairing, inbound `0.0.0.0` traffic. `opencode2 service status` shows the current hostname is `0.0.0.0`, so the phone connects over the LAN. If inbound is blocked, add `network.open_port = [ 49374 ]` to the service profile (post-switch fix).
- **Overlap of `--allow ~/GitHub` with the read-only reference grants** in `readPaths`.
- **A service restart cancels running agent work.** `service set` stops the service; launchd restarts it.
- **Out of scope, pre-existing:** `agents/main.md` says "Git only lets you update the branch this session started on", but `WORKFLOW.md` says neither git edge restricts ref updates. Left unchanged.

## Decisions

User: one sandboxed service, no dedicated phone server; the workdirs are everything under `~/GitHub` and `~/GitLab` (nix included) plus all worktrees, and nothing outside them is writable; use the global `service.json`; no approval dialog: push and MR approval are allowed in the service and unchanged (terminal) in the standalone lanes; clients attach with `--server` and fall back to today's standalone sandbox outside the workdirs, with the existing configuration kept; skip the auto-start race; recheck the permissions and the `diagnosing-nono-sandbox` skill later.

My calls (to check while reading): approvals allowed through a generic approve-to-allow transformation; `KeepAlive = true`; sourcing `hm-session-vars.sh` in the runner; the direnv shell wrapper in scope; Seatbelt deny for `opencode.json(c)` and `.opencode/`; the wrapper errors (no silent fallback) when the service is down inside the workdirs and refuses `$HOME` and `/`; removing `WM_WORKTREES` but keeping `WM_TOPLEVEL`; `remote` stays off unless the user needs it.

## Security review of the change (classes in scope: process execution, secrets, network exposure)

- High (confirmed, fixed): sandbox could read the shared service password. Fix is in the tree.
- Medium (design accepted): wide write grant including this flake; a prompt-injected session in one project can edit another project or the sandbox definitions. Mitigation: review flake diffs before every switch.
- Medium (design accepted): the session can read the service password and, with `remote` on, the remote route.
- Medium (design accepted): in the service `git push`, `glab mr approve` and `gh pr review` run without a prompt, so a prompt-injected session can push to any reachable remote or approve MRs as the agent identity. The hard denies still apply.
- Medium (design accepted): a checkout's own plugin with a TUI part would load in the unsandboxed client (see "Scope rule and project config").
- Medium (suspicion): the fallback lane granted `$HOME` read-write if started there. Mitigated by the wrapper refusing `$HOME` and `/`; a direct `opencode-standalone` call is not covered.

## Left to the builder

File names beyond those given, the exact launchd keys, the shape of the approve-to-allow transformation, the exact Seatbelt regexes, how the wrapper detects "under the workdirs" (read `programs.nono.trustedRoots` rather than repeating the paths), and the verification checklist order. The builder should keep the diff small, match the existing module style and add no dependency beyond `jq` from nixpkgs.
