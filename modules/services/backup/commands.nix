{ config, lib, ... }:
let
  inherit (config.flake.lib.backup)
    dumpInstance
    jobsOf
    mkPostgresRestoreScript
    mkSqliteRestoreScript
    restoreStopContainers
    ;

  # Always quoted: shellcheck reads an unquoted user=job-ops as arithmetic.
  quote = s: "'${lib.replaceStrings [ "'" ] [ "'\\''" ] s}'";
  bashArray = xs: "(${lib.concatMapStringsSep " " quote xs})";
in
{
  # backup-run and backup-restore for every backup job of the host, generated
  # from services.backup.jobs. Both run as root.
  flake.modules.nixos.backup-commands =
    {
      config,
      pkgs,
      ...
    }:
    let
      jobs = jobsOf config;
      socketDir = config.services.backup-gateway.socketDir;
      systemctl = config.systemd.package;
      sqliteRestore = lib.getExe (mkSqliteRestoreScript pkgs);

      jobNames = lib.concatMapStringsSep " " (j: j.name) jobs;
      timerUnits = j: map (provider: "restic-backups-${j.name}-${provider}") j.job.providers;

      backupRun = pkgs.writeShellApplication {
        name = "backup-run";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.util-linux
          systemctl
        ];
        text = ''
          die() {
            echo "backup-run: $*" >&2
            exit 1
          }

          usage() {
            echo "usage: backup-run <job|all>" >&2
            echo "jobs: ${jobNames}" >&2
            echo "Starts the scheduled backup unit of the job as its user and waits for it." >&2
          }

          job_info() {
            user=""
            units=()
            dumps=()
            case "$1" in
              ${lib.concatMapStringsSep "\n" (j: ''
                ${quote j.name})
                  user=${quote j.user}
                  units=${bashArray (timerUnits j)}
                  dumps=${bashArray (lib.optional (j.job.db != null) "${j.job.db.type}-dump-${j.name}")}
                  ;;'') jobs}
              *) return 1 ;;
            esac
          }

          run_job() {
            local job=$1 uid start unit result lock status=0
            job_info "$job" || die "unknown job '$job'"
            # backup-restore holds the same lock while it puts the job's data back.
            exec {lock}> "/run/lock/backup-$job.lock"
            if ! flock -n "$lock"; then
              echo "== $job: a backup-restore or another backup-run is running, nothing started" >&2
              exec {lock}>&-
              return 1
            fi
            uid=$(id -u "$user")
            for unit in "''${units[@]}"; do
              start=$(date +%s)
              echo "== $job: running $unit.service as $user"
              systemctl --user --machine="$user@.host" start --wait "$unit.service" || true
              result=$(systemctl --user --machine="$user@.host" show --property=Result --value "$unit.service")

              local matches=("_SYSTEMD_USER_UNIT=$unit.service") dump
              for dump in "''${dumps[@]}"; do
                matches+=("_SYSTEMD_USER_UNIT=$dump.service")
              done
              journalctl --no-pager --since "@$start" "_UID=$uid" "''${matches[@]}" || true

              if [ "$result" = success ]; then
                echo "== $job: $unit succeeded"
              else
                echo "== $job: $unit FAILED ($result)" >&2
                status=1
              fi
            done
            exec {lock}>&-
            return "$status"
          }

          [ "$(id -u)" -eq 0 ] || die "run as root"
          [ $# -eq 1 ] || {
            usage
            exit 2
          }

          if [ "$1" = all ]; then
            failed=()
            for job in ${jobNames}; do
              run_job "$job" || failed+=("$job")
            done
            if [ "''${#failed[@]}" -gt 0 ]; then
              die "failed: ''${failed[*]}"
            fi
          else
            run_job "$1"
          fi
        '';
      };

      backupRestore = pkgs.writeShellApplication {
        name = "backup-restore";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.gzip
          pkgs.jq
          pkgs.restic
          pkgs.util-linux
          systemctl
        ];
        text = ''
          die() {
            echo "backup-restore: $*" >&2
            exit 1
          }

          usage() {
            echo "usage: backup-restore <job>[:<provider>] list" >&2
            echo "       backup-restore <job>[:<provider>] extract <dir> [snapshot]" >&2
            echo "       backup-restore <job>[:<provider>] restore [snapshot] [--only files|db] [--dry-run] [--yes]" >&2
            echo "jobs: ${jobNames}" >&2
            echo "Without :<provider>, list shows every provider and the others use the job's first." >&2
          }

          job_info() {
            user=""
            group=""
            home=""
            repos=()
            key=""
            paths=()
            services=()
            stop=()
            db_type=""
            dump=""
            safety_base=""
            sqlite_path=""
            pg_container=""
            pg_user=""
            podman=""
            case "$1" in
              ${lib.concatMapStringsSep "\n" (
                j:
                let
                  inst = dumpInstance j.hm j.name j.job;
                  sqlite = inst != null && inst.type == "sqlite";
                  postgres = inst != null && inst.type == "postgresql";
                  podmanDb = postgres && inst.container != null && inst.container.type == "podman";
                in
                ''
                  ${quote j.name})
                    user=${quote j.user}
                    group=${quote j.group}
                    home=${quote config.users.users.${j.user}.home}
                    repos=${
                      bashArray (map (p: "${p}=rest:http+unix://${socketDir}/${j.name}-${p}.sock:/") j.job.providers)
                    }
                    key=${quote (toString j.job.encryptionKey)}
                    paths=${bashArray j.job.paths}
                    services=${bashArray (timerUnits j)}
                    stop=${bashArray (restoreStopContainers j.hm j.name j.job)}
                    db_type=${quote (if inst == null then "" else inst.type)}
                    dump=${quote (if inst == null then "" else inst.outputPath)}
                    safety_base=${quote (if inst == null then "" else dirOf inst.backupDir)}
                    sqlite_path=${quote (if sqlite then inst.dbPath else "")}
                    pg_container=${quote (if podmanDb then inst.container.name else "")}
                    pg_user=${quote (if postgres then inst.user else "")}
                    podman=${quote (lib.getExe j.hm.services.podman.package)}
                    ;;''
              ) jobs}
              *) return 1 ;;
            esac
          }

          user_systemctl() {
            systemctl --user --machine="$user@.host" "$@"
          }

          [ "$(id -u)" -eq 0 ] || die "run as root"
          if [ $# -lt 2 ]; then
            usage
            exit 2
          fi
          job=''${1%%:*}
          provider=""
          if [ "$job" != "$1" ]; then
            provider=''${1#*:}
          fi
          cmd=$2
          shift 2
          job_info "$job" || {
            usage
            die "unknown job '$job'"
          }
          [ "''${#repos[@]}" -gt 0 ] || die "$job has no providers"

          repo_of() {
            local entry
            for entry in "''${repos[@]}"; do
              if [ "''${entry%%=*}" = "$1" ]; then
                echo "''${entry#*=}"
                return 0
              fi
            done
            return 1
          }

          # The repository is reached through the append-only gateway socket of
          # the job and provider. Restoring only reads, so that is enough.
          all_providers=0
          if [ -n "$provider" ]; then
            RESTIC_REPOSITORY=$(repo_of "$provider") || die "$job has no provider '$provider'"
          else
            all_providers=1
            provider=''${repos[0]%%=*}
            RESTIC_REPOSITORY=''${repos[0]#*=}
          fi
          export RESTIC_REPOSITORY
          export RESTIC_PASSWORD_FILE=$key
          export RESTIC_CACHE_DIR=/var/cache/backup-restore/$job
          mkdir -p "$RESTIC_CACHE_DIR"

          case "$cmd" in
            list)
              if [ "$all_providers" = 1 ]; then
                status=0
                for entry in "''${repos[@]}"; do
                  echo "== ''${entry%%=*}"
                  RESTIC_REPOSITORY=''${entry#*=} restic snapshots || status=1
                done
                exit "$status"
              fi
              restic snapshots
              ;;

            extract)
              [ $# -ge 1 ] && [ $# -le 2 ] || {
                usage
                exit 2
              }
              dir=$1
              snapshot=''${2:-latest}
              # Only a directory made here is private: an existing one keeps its mode.
              if [ ! -e "$dir" ]; then
                mkdir -p "$dir"
                chmod 0700 "$dir"
              fi
              restic restore "$snapshot" --target "$dir"
              echo "restored $snapshot of $job into $dir"
              ;;

            restore)
              snapshot=latest
              only=all
              dry_run=0
              assume_yes=0
              while [ $# -gt 0 ]; do
                case "$1" in
                  --only)
                    [ $# -ge 2 ] || die "--only takes files or db"
                    only=$2
                    shift 2
                    ;;
                  --dry-run)
                    dry_run=1
                    shift
                    ;;
                  --yes)
                    assume_yes=1
                    shift
                    ;;
                  -*) die "unknown option $1" ;;
                  *)
                    snapshot=$1
                    shift
                    ;;
                esac
              done
              case "$only" in
                all | files | db) ;;
                *) die "--only takes files or db" ;;
              esac

              do_files=0
              do_db=0
              if [ "$only" != db ] && [ "''${#paths[@]}" -gt 0 ]; then
                do_files=1
              fi
              if [ "$only" != files ] && [ -n "$db_type" ]; then
                do_db=1
              fi
              if [ "$do_files" = 0 ] && [ "$do_db" = 0 ]; then
                die "nothing to restore for $job with --only $only"
              fi
              if [ "$do_db" = 1 ] && [ "$db_type" = postgresql ] && [ -z "$pg_container" ]; then
                die "$job: only a PostgreSQL database in a podman container can be restored"
              fi

              # One snapshot for the whole restore. restic looks "latest" up again
              # on every call, so a backup that finishes half way would give the
              # database of one snapshot and the files of the next.
              snapshot_id=$(restic snapshots --json "$snapshot" | jq -r 'if length == 1 then .[0].id else empty end')
              [ -n "$snapshot_id" ] || die "'$snapshot' does not match exactly one snapshot"

              ts=$(date +%Y%m%dT%H%M%S)
              safety=$safety_base/pre-restore-$ts

              echo "job:       $job (user $user), from $provider"
              restic snapshots "$snapshot_id"
              echo "stops:     timers of ''${services[*]}; containers ''${stop[*]}"
              if [ "$do_files" = 1 ]; then
                echo "files:     ''${paths[*]} (restored in place, files that are not in the snapshot stay)"
              fi
              if [ "$do_db" = 1 ]; then
                echo "database:  $db_type from $dump; the current one is saved in $safety first"
              fi
              if [ "$dry_run" = 1 ]; then
                exit 0
              fi
              if [ "$assume_yes" != 1 ]; then
                [ -t 0 ] || die "no terminal to ask on, pass --yes"
                read -r -p "Overwrite the live data of $job? [y/N] " answer
                case "$answer" in
                  y | Y) ;;
                  *) die "aborted" ;;
                esac
              fi

              # backup-run takes the same lock, so it cannot start a backup of this
              # job while the data is being put back. It goes with this process.
              exec {lock}> "/run/lock/backup-$job.lock"
              flock -n "$lock" || die "$job: a backup-run or another backup-restore is running"

              uid=$(id -u "$user")
              stage=$(mktemp -d /var/tmp/backup-restore.XXXXXX)
              stopped=0
              resume=()
              cleanup() {
                local rc=$?
                rm -rf "$stage"
                if [ "$rc" -ne 0 ] && [ "$stopped" = 1 ]; then
                  echo "backup-restore: FAILED. The services stay stopped; nothing was started again." >&2
                  if [ "''${#resume[@]}" -gt 0 ]; then
                    echo "To start them once you have looked at it:" >&2
                    echo "  systemctl --user --machine=$user@.host start ''${resume[*]}" >&2
                  fi
                  if [ -d "$safety" ]; then
                    echo "The previous database is in $safety" >&2
                  fi
                fi
              }
              trap cleanup EXIT

              # Everything that can be checked without touching the live data comes first.
              if [ "$do_db" = 1 ]; then
                restic restore "$snapshot_id" --target "$stage" --include "$dump"
                [ -s "$stage$dump" ] || die "the snapshot has no dump at $dump"
                gzip -t "$stage$dump"
                if [ "$db_type" = sqlite ]; then
                  ${sqliteRestore} --check "$stage$dump"
                fi
              fi

              unit_state() {
                user_systemctl show --property=ActiveState --value "$1"
              }
              is_up() {
                case "$(unit_state "$1")" in
                  active | activating | reloading) return 0 ;;
                  *) return 1 ;;
                esac
              }

              timers=()
              for unit in "''${services[@]}"; do
                timers+=("$unit.timer")
              done
              containers=()
              for container in "''${stop[@]}"; do
                containers+=("podman-$container.service")
              done

              # Note what runs before anything is stopped: stopping a container also
              # stops the ones that Require it, and those would then look idle.
              for unit in "''${timers[@]}" "''${containers[@]}"; do
                if is_up "$unit"; then
                  resume+=("$unit")
                fi
              done

              # Timers first, and only then look for a backup that is running: a
              # timer that fires between the look and the stop would start one on
              # the files below. Stopping a timer does not stop its service.
              stopped=1
              for unit in "''${timers[@]}"; do
                user_systemctl stop "$unit"
              done
              for unit in "''${services[@]}"; do
                state=$(unit_state "$unit.service")
                case "$state" in
                  inactive | failed) ;;
                  *)
                    for timer in "''${resume[@]}"; do
                      case "$timer" in
                        *.timer) user_systemctl start "$timer" ;;
                      esac
                    done
                    stopped=0
                    die "a backup of $job is running ($state), retry when it is done"
                    ;;
                esac
              done
              for unit in "''${containers[@]}"; do
                user_systemctl stop "$unit"
              done

              if [ "$do_files" = 1 ]; then
                # restic also gives every parent directory of what it restores
                # (/var, /var/lib, ...) the owner, mode and mtime it had in the
                # snapshot. Note them now and put them back afterwards.
                parents=()
                parent_meta=()
                for path in "''${paths[@]}"; do
                  dir=$(dirname "$path")
                  while :; do
                    if [ -d "$dir" ]; then
                      parents+=("$dir")
                      parent_meta+=("$(stat -L -c '%u %g %a %Y' -- "$dir")")
                    fi
                    if [ "$dir" = / ]; then
                      break
                    fi
                    dir=$(dirname "$dir")
                  done
                done

                includes=()
                for path in "''${paths[@]}"; do
                  includes+=(--include "$path")
                done
                restic restore "$snapshot_id" --target / "''${includes[@]}"

                for i in "''${!parents[@]}"; do
                  if [ "$(stat -L -c '%u %g %a %Y' -- "''${parents[$i]}")" != "''${parent_meta[$i]}" ]; then
                    read -r own_uid own_gid own_mode own_mtime <<< "''${parent_meta[$i]}"
                    chown "$own_uid:$own_gid" "''${parents[$i]}"
                    chmod "$own_mode" "''${parents[$i]}"
                    touch -d "@$own_mtime" "''${parents[$i]}"
                  fi
                done
              fi

              if [ "$do_db" = 1 ]; then
                case "$db_type" in
                  sqlite)
                    ${sqliteRestore} "$stage$dump" "$sqlite_path" "$safety" "$user:$group"
                    ;;
                  postgresql)
                    pg_exec() {
                      runuser -u "$user" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" \
                        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$podman" exec "$@"
                    }
                    user_systemctl start "podman-$pg_container.service"
                    ready=0
                    for _ in $(seq 1 60); do
                      if pg_exec "$pg_container" pg_isready -q -U "$pg_user"; then
                        ready=1
                        break
                      fi
                      sleep 2
                    done
                    [ "$ready" = 1 ] || die "the database in $pg_container does not accept connections"

                    install -d -m 0700 "$safety"
                    pg_exec "$pg_container" pg_dumpall -U "$pg_user" --clean | gzip > "$safety/pre-restore_dump.sql.gz"
                    echo "saved the current database to $safety/pre-restore_dump.sql.gz"
                    ${lib.getExe (mkPostgresRestoreScript pkgs)} "$stage$dump" \
                      runuser -u "$user" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" \
                      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
                      "$podman" exec -i "$pg_container" psql -U "$pg_user" -d postgres
                    ;;
                  *) die "unsupported database type $db_type" ;;
                esac
              fi

              if [ "''${#resume[@]}" -gt 0 ]; then
                user_systemctl start "''${resume[@]}"
              fi
              stopped=0
              echo "restored $job from snapshot ''${snapshot_id:0:8}"
              for unit in "''${resume[@]}"; do
                echo "$unit: $(user_systemctl is-active "$unit" || true)"
              done
              if [ -d "$safety" ]; then
                echo "the previous database is in $safety, remove it when you no longer need it"
              fi
              ;;

            *)
              usage
              exit 2
              ;;
          esac
        '';
      };
    in
    {
      config = lib.mkIf (jobs != [ ]) {
        environment.systemPackages = [
          backupRun
          backupRestore
        ];
      };
    };
}
