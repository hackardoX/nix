{
  flake.modules.homeManager.zellij =
    { config, pkgs, ... }:
    {
      # zellij-summon NAME COMMAND...: keep a single floating popup titled NAME in the current tab.
      # Zellij cannot move a terminal pane between tabs, so a copy living in another tab is closed
      # and COMMAND is started again here, instead of switching the user to that tab.
      home.packages = [
        (pkgs.writeShellApplication {
          name = "zellij-summon";
          runtimeInputs = [
            config.programs.zellij.package
            pkgs.jq
          ];
          text = ''
            name=$1
            shift

            tab=$(zellij action current-tab-info --json | jq -r '.tab_id')
            panes=$(zellij action list-panes --json |
              jq -c --arg name "$name" '[.[] | select(.is_plugin == false and .title == $name)]')

            here=$(jq -r --argjson tab "$tab" 'first(.[] | select(.tab_id == $tab) | .id) // empty' <<<"$panes")
            if [ -n "$here" ]; then
              exec zellij action focus-pane-id "terminal_$here"
            fi

            while IFS= read -r id; do
              zellij action close-pane --pane-id "terminal_$id" || true
            done < <(jq -r '.[].id' <<<"$panes")

            # Start in the cwd of the focused pane of this tab.
            cwd=$(zellij action list-panes --json |
              jq -r --argjson tab "$tab" \
                'first(.[] | select(.is_plugin == false and .is_focused and .tab_id == $tab) | .pane_cwd) // empty')

            exec zellij action new-pane --floating --close-on-exit --name "$name" \
              ''${cwd:+--cwd "$cwd"} --x 5% --y 5% --width 90% --height 90% -- "$@"
          '';
        })
      ];
    };
}
