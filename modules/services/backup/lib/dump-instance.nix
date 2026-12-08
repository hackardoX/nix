{
  # The dump instance of a job: where its dump is written and how the database
  # is reached. Null for a job without a database.
  flake.lib.backup.dumpInstance =
    hm: name: job:
    if job.db == null then null else hm.services."${job.db.type}-dump".instances.${name};
}
