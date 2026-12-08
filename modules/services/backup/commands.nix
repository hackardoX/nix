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

      jobNames = lib.concatMapStringsSep " " (j: j.name) jobs;
      timerUnits = j: map (provider: "restic-backups-${j.name}-${provider}") j.job.providers;

      backupRun = pkgs.writeShellApplication {
        name = "backup-run";
        runtimeInputs = [
          pkgs.coreutils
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
            local job=$1 uid start unit result status=0
            job_info "$job" || die "unknown job '$job'"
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
            echo "usage: backup-restore <job> list" >&2
            echo "       backup-restore <job> extract <dir> [snapshot]" >&2
            echo "       backup-restore <job> restore [snapshot] [--only files|db] [--dry-run] [--yes]" >&2
            echo "jobs: ${jobNames}" >&2
          }

          job_info() {
            user=""
            group=""
            home=""
            repo=""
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
                    repo=${quote "rest:http+unix://${socketDir}/${j.name}.sock:/"}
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
          job=$1
          cmd=$2
          shift 2
          job_info "$job" || {
            usage
            die "unknown job '$job'"
          }

          # The repository is reached through the job's append-only gateway socket.
          # Restoring only reads, so that is enough.
          export RESTIC_REPOSITORY=$repo
          export RESTIC_PASSWORD_FILE=$key
          export RESTIC_CACHE_DIR=/var/cache/backup-restore/$job
          mkdir -p "$RESTIC_CACHE_DIR"

          case "$cmd" in
            list)
              restic snapshots
              ;;

            extract)
              [ $# -ge 1 ] && [ $# -le 2 ] || {
                usage
                exit 2
              }
              dir=$1
              snapshot=''${2:-latest}
              mkdir -p "$dir"
              chmod 0700 "$dir"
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

              ts=$(date +%Y%m%dT%H%M%S)
              safety=$safety_base/pre-restore-$ts

              echo "job:       $job (user $user)"
              restic snapshots "$snapshot"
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
                restic restore "$snapshot" --target "$stage" --include "$dump"
                [ -s "$stage$dump" ] || die "the snapshot has no dump at $dump"
                gzip -t "$stage$dump"
              fi
              for unit in "''${services[@]}"; do
                if user_systemctl is-active --quiet "$unit.service"; then
                  die "$unit.service is running, retry when the backup is done"
                fi
              done

              stop_unit() {
                if user_systemctl is-active --quiet "$1"; then
                  resume+=("$1")
                fi
                user_systemctl stop "$1"
              }
              stopped=1
              for unit in "''${services[@]}"; do
                stop_unit "$unit.timer"
              done
              for container in "''${stop[@]}"; do
                stop_unit "podman-$container.service"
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
                restic restore "$snapshot" --target / "''${includes[@]}"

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
                    ${lib.getExe (mkSqliteRestoreScript pkgs)} "$stage$dump" "$sqlite_path" "$safety" "$user:$group"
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
              echo "restored $job from $snapshot"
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
