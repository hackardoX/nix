{ config, lib, ... }:
let
  inherit (config.flake.lib.backup) dumpInstance;
in
{
  # The containers backup-restore stops while it puts a job's data back. They
  # are the podman containers of the job's user that either mount a host path
  # overlapping the job's paths (or its SQLite file), or Require the database
  # container. The database container itself keeps running: a PostgreSQL restore
  # needs it. A job whose list is empty fails the homelab/backup check, so a new
  # job cannot be restored under a running service.
  flake.lib.backup.restoreStopContainers =
    hm: name: job:
    let
      containers = hm.services.podman.containers or { };
      inst = dumpInstance hm name job;
      watched = job.paths ++ lib.optional (inst != null && inst.type == "sqlite") inst.dbPath;
      dbContainer = if inst != null && inst.container != null then inst.container.name else null;
      dbUnit = "podman-${toString dbContainer}.service";

      hostPaths =
        c: lib.filter (lib.hasPrefix "/") (map (v: lib.head (lib.splitString ":" v)) (c.volumes or [ ]));
      overlaps =
        a: b:
        let
          x = lib.removeSuffix "/" a;
          y = lib.removeSuffix "/" b;
        in
        x == y || lib.hasPrefix "${y}/" x || lib.hasPrefix "${x}/" y;
      mountsData = c: lib.any (p: lib.any (overlaps p) watched) (hostPaths c);
      needsDb =
        c:
        dbContainer != null
        && lib.elem dbUnit (lib.toList (((c.extraConfig or { }).Unit or { }).Requires or [ ]));
    in
    lib.filter (n: n != dbContainer && (mountsData containers.${n} || needsDb containers.${n})) (
      lib.attrNames containers
    );
}
