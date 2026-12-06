{
  flake.modules.nixos.homelab-security =
    nixosArgs@{ pkgs, ... }:
    let
      ntfy = nixosArgs.config.services.ntfy-notify;
      db = toString nixosArgs.config.services.crowdsec.settings.config.db_config.db_path;
    in
    {
      systemd.services.crowdsec-ntfy = {
        description = "Send ntfy notifications for new CrowdSec decisions";
        path = [
          pkgs.sqlite
          pkgs.curl
          pkgs.util-linux
        ];
        serviceConfig = {
          Type = "oneshot";
          User = nixosArgs.config.services.crowdsec.user;
          Group = nixosArgs.config.services.crowdsec.group;
          SupplementaryGroups = [ "homelab-users" ];
          StateDirectory = "crowdsec-ntfy";
        };
        script = ''
          set -euo pipefail

          DB="${db}"
          STATE=/var/lib/crowdsec-ntfy/last_decision
          TOKEN_FILE=${nixosArgs.config.sops.secrets."alerting/ntfy_token".path}
          TOPIC_FILE=${nixosArgs.config.sops.secrets."alerting/ntfy_topic".path}

          # Read-only, and wait up to 5s if CrowdSec holds a write lock. Always
          # called inside $(...), so a failure aborts the script via set -e.
          query() {
            sqlite3 -readonly -cmd '.timeout 5000' -separator '|' "$DB" "$1"
          }

          max=$(query "SELECT COALESCE(MAX(id), 0) FROM decisions;")

          if [[ -s "$STATE" ]]; then
            last=$(cat "$STATE")
          else
            # First run: start from now instead of replaying every old decision.
            last=$max
            echo "$last" > "$STATE"
          fi

          # Corrupt state, or the DB was recreated and ids restarted lower.
          if ! [[ "$last" =~ ^[0-9]+$ ]] || (( last > max )); then
            last=$max
            echo "$last" > "$STATE"
          fi

          token=$(cat "$TOKEN_FILE")
          url="${ntfy.url}/$(cat "$TOPIC_FILE")"

          # Returns non-zero if the notification could not be delivered.
          send() {
            local kind="$1" value="$2" expires="$3" scenario="$4"
            # The URL (it holds the topic) and the token go on stdin so they
            # stay out of the process list; printf is a shell builtin.
            printf 'url = "%s"\nheader = "Authorization: Bearer %s"\n' "$url" "$token" \
              | curl -sf -o /dev/null --max-time 10 -K - \
              -H "Title: CrowdSec: $kind banned" \
              -H "Priority: high" \
              -H "Tags: warning,skull" \
              -d "$kind '$value' banned by CrowdSec ($scenario) until $expires"
          }

          # Local engine and manual decisions only; the community blocklist
          # (origin 'CAPI') would flood the topic.
          rows=$(query "SELECT id, until, scope, value, scenario
                          FROM decisions
                         WHERE id > $last AND origin IN ('crowdsec','cscli') AND simulated = 0
                         ORDER BY id;")

          failed=0
          if [[ -n "$rows" ]]; then
            while IFS='|' read -r id expires scope value scenario; do
              if send "$scope" "$value" "$expires" "$scenario"; then
                last=$id
                echo "$last" > "$STATE"
              else
                # Leave the state at the last delivered id so this decision is
                # retried on the next timer run.
                logger -t crowdsec-ntfy "ntfy notification failed for $scope $value, will retry"
                failed=1
                break
              fi
            done <<< "$rows"
          fi

          exit "$failed"
        '';
      };

      systemd.timers.crowdsec-ntfy = {
        description = "Poll CrowdSec database for new decisions";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1m";
          OnUnitActiveSec = "5m";
          AccuracySec = "1m";
        };
      };
    };
}
