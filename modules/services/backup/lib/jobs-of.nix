{ lib, ... }:
{
  # Every backup job of every home-manager user of a NixOS configuration. The
  # gateway, Backrest and the backup-run and backup-restore commands are all
  # generated from this list, so a new job needs no other wiring.
  flake.lib.backup.jobsOf =
    nixosConfig:
    lib.concatLists (
      lib.mapAttrsToList (
        user: hm:
        lib.mapAttrsToList (name: job: {
          inherit
            name
            user
            job
            hm
            ;
          group = nixosConfig.users.users.${user}.group;
        }) (hm.services.backup.jobs or { })
      ) (nixosConfig.home-manager.users or { })
    );
}
