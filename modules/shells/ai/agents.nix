{
  flake.modules.homeManager.ai-agents = {
    programs.opencode.settings = {
      default_agent = "main";
      agents = {
        build = {
          disabled = true;
        };
        plan = {
          disabled = true;
        };
        main = {
          description = "Plans, implements, verifies and reviews changes";
          mode = "primary";
          color = "#7aa2f7";
          system = builtins.readFile ./agents/main.md;
          permissions = [
            {
              action = "subagent";
              resource = "*";
              effect = "deny";
            }
            {
              action = "subagent";
              resource = "explore";
              effect = "allow";
            }
            {
              action = "subagent";
              resource = "lumo";
              effect = "allow";
            }

            # No shell deny here: the global shell asks apply (the Lima VM relaxes
            # them to allow, and the VM is the boundary). The rules below are the
            # exceptions.

            # Commits are not prompted; only commit when the user asks.
            {
              action = "shell";
              resource = "git add *";
              effect = "allow";
            }
            {
              action = "shell";
              resource = "git commit *";
              effect = "allow";
            }

            # Ask on the host, since workmux would open windows there. The Lima VM
            # relaxes shell asks to allow.
            {
              action = "shell";
              resource = "workmux *";
              effect = "ask";
            }

            # merge is the user's decision, open-pr needs gh, and worktree and
            # coordinator dispatch other agents. main calls the workmux CLI directly
            # instead.
            {
              action = "skill";
              resource = "worktree";
              effect = "deny";
            }
            {
              action = "skill";
              resource = "merge";
              effect = "deny";
            }
            {
              action = "skill";
              resource = "coordinator";
              effect = "deny";
            }
            {
              action = "skill";
              resource = "open-pr";
              effect = "deny";
            }
          ];
        };
      };
    };
  };
}
