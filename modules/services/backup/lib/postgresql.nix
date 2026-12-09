{ lib, ... }:
{
  # Dumps a whole PostgreSQL cluster with pg_dumpall --clean, in a container or
  # on the host. mkPostgresRestoreScript replays it.
  flake.lib.backup.mkPostgresDumpScript =
    pkgs: name: instanceCfg:
    let
      runner =
        if instanceCfg.container != null then
          if instanceCfg.container.type == "podman" then
            "${pkgs.podman}/bin/podman exec ${lib.escapeShellArg instanceCfg.container.name}"
          else
            "${pkgs.docker}/bin/docker exec ${lib.escapeShellArg instanceCfg.container.name}"
        else
          "";
    in
    pkgs.writeShellScript "postgresql-dump-${name}" ''
      set -euo pipefail

      OUT_DIR="${instanceCfg.backupDir}"
      FINAL_FILE="${instanceCfg.backupDir}/${instanceCfg.filename}"
      TMP_FILE="${instanceCfg.backupDir}/.${instanceCfg.filename}.tmp"

      cleanup() { rm -f "$TMP_FILE"; }
      trap cleanup EXIT

      mkdir -p "$OUT_DIR"

      ${runner} pg_dumpall -U "${instanceCfg.user}" --clean --if-exists \
        | ${pkgs.gzip}/bin/gzip -${toString instanceCfg.compressionLevel} > "$TMP_FILE"

      mv "$TMP_FILE" "$FINAL_FILE"
    '';

  # Replays a dump made by mkPostgresDumpScript (pg_dumpall --clean). The psql
  # command, for example `podman exec -i <container> psql -U <user> -d postgres`,
  # comes after the dump file, so the same script serves backup-restore and the
  # homelab/backup-restore-postgres check.
  #
  # A --clean dump of a whole cluster always produces a few errors, such as the
  # one for dropping the role it runs as. Those are expected and not shown. So
  # are the errors for dropping a role or database that is not there, which a
  # dump made without --if-exists (the older snapshots) gives when it is replayed
  # into a cluster that lacks them. Any other error is listed and the script
  # exits with 3, because the database may be half restored.
  flake.lib.backup.mkPostgresRestoreScript =
    pkgs:
    pkgs.writeShellApplication {
      name = "postgres-restore";
      runtimeInputs = [
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.gzip
      ];
      text = ''
        if [ $# -lt 2 ]; then
          echo "usage: postgres-restore <dump.sql.gz> <psql command...>" >&2
          exit 2
        fi
        dump=$1
        shift

        gzip -t "$dump"
        errors=$(mktemp)
        trap 'rm -f "$errors"' EXIT

        if ! gzip -dc "$dump" | "$@" -X -q > /dev/null 2> "$errors"; then
          cat "$errors" >&2
          exit 1
        fi

        unexpected=$(grep -E 'ERROR|FATAL' "$errors" \
          | grep -Ev 'current user cannot be dropped|already exists|cannot be dropped because some objects depend on it|cannot drop the currently open database|ERROR: +(role|database) "[^"]*" does not exist' \
          || true)
        if [ -n "$unexpected" ]; then
          echo "postgres-restore: unexpected errors while replaying $dump:" >&2
          echo "$unexpected" | head -n 20 >&2
          exit 3
        fi
      '';
    };
}
