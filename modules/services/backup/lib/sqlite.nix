{
  # Shared with the homelab/backup check, which runs the script.
  flake.lib.backup.mkSqliteDumpScript =
    pkgs: name: instanceCfg:
    pkgs.writeShellScript "sqlite-dump-${name}" ''
      set -euo pipefail

      OUT_DIR="${instanceCfg.backupDir}"
      FINAL_FILE="${instanceCfg.backupDir}/${instanceCfg.filename}"
      TMP_FILE="${instanceCfg.backupDir}/.${instanceCfg.filename}.tmp"

      cleanup() { rm -f "$TMP_FILE"; }
      trap cleanup EXIT

      mkdir -p "$OUT_DIR"

      ${pkgs.sqlite}/bin/sqlite3 "${instanceCfg.dbPath}" ".backup '${instanceCfg.backupDir}/.${name}_dump.db'"

      # -c: without it gzip writes <file>.gz next to the source and leaves
      # $TMP_FILE empty, and the next run refuses to overwrite that <file>.gz.
      ${pkgs.gzip}/bin/gzip -c -${toString instanceCfg.compressionLevel} "${instanceCfg.backupDir}/.${name}_dump.db" > "$TMP_FILE"

      rm -f "${instanceCfg.backupDir}/.${name}_dump.db"

      mv "$TMP_FILE" "$FINAL_FILE"
    '';

  # Puts a dump made by mkSqliteDumpScript back in place of a live database. Used
  # by backup-restore and run by the homelab/backup-restore-sqlite check.
  # With --check it only reads the dump, so backup-restore can refuse a bad one
  # before it stops anything.
  #
  # The old database goes to <safety-dir> first. A WAL or SHM file next to it is
  # truncated, not removed: job-ops bind-mounts them as single files, so they
  # must exist when its container starts, and a WAL that belongs to the old
  # database must not be replayed into the new one.
  flake.lib.backup.mkSqliteRestoreScript =
    pkgs:
    pkgs.writeShellApplication {
      name = "sqlite-restore";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.gzip
        pkgs.sqlite
      ];
      text = ''
        usage() {
          echo "usage: sqlite-restore --check <dump.db.gz>" >&2
          echo "       sqlite-restore <dump.db.gz> <database> <safety-dir> [owner[:group]]" >&2
          exit 2
        }

        # check_dump <dump> <file>: unpacks the dump into <file> and checks that
        # it is a healthy database.
        check_dump() {
          gzip -t "$1"
          gzip -dc "$1" > "$2"
          if [ "$(sqlite3 "$2" 'PRAGMA integrity_check;')" != ok ]; then
            echo "sqlite-restore: $1 does not hold a healthy database" >&2
            exit 1
          fi
        }

        if [ "''${1:-}" = --check ]; then
          [ $# -eq 2 ] || usage
          tmp=$(mktemp)
          trap 'rm -f "$tmp"' EXIT
          check_dump "$2" "$tmp"
          exit 0
        fi

        if [ $# -lt 3 ] || [ $# -gt 4 ]; then
          usage
        fi
        dump=$1
        db=$2
        safety=$3
        owner=''${4:-}

        tmp=$(mktemp "$db.restore.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        check_dump "$dump" "$tmp"

        mkdir -p "$safety"
        name=$(basename "$db")
        if [ -e "$db" ]; then
          chown --reference="$db" "$tmp"
          chmod --reference="$db" "$tmp"
          mv "$db" "$safety/$name"
        elif [ -n "$owner" ]; then
          chown "$owner" "$tmp"
          chmod 0640 "$tmp"
        fi

        for suffix in -wal -shm; do
          if [ -e "$db$suffix" ]; then
            cp -a "$db$suffix" "$safety/$name$suffix"
            : > "$db$suffix"
          fi
        done

        mv "$tmp" "$db"
        trap - EXIT
      '';
    };
}
