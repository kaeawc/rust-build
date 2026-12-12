- Background jobs: a job whose worker died on its last attempt is discarded by the hourly rescue
  instead of being run again past `max_attempts`, so a job that crashes its worker every time no
  longer retries forever.
- The in-memory job store no longer panics when a job is retried or snoozed for longer than the
  clock can represent (`Duration::MAX`); it schedules the job for "never".
