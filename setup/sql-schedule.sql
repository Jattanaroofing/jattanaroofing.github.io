-- =====================================================================
--  OPTIONAL — AUTOMATIC BACKUP SCHEDULE
--  Run AFTER the Part 2 upgrade and AFTER Google Drive is connected in the app.
--  Uses Supabase's built-in pg_cron (scheduler) and pg_net (web requests).
--
--  Every 5 minutes the database checks, on its own:
--    * were there changes since the last good backup, and has the
--      "minimum gap" (Admin Settings) passed?   -> automatic backup
--    * otherwise, no successful backup in ~23 hours and it's past the
--      daily backup hour?                        -> scheduled backup
--  It only sends a request to the drive-backup function; the function
--  does the actual (verified) upload.
-- =====================================================================
create extension if not exists pg_net;
create extension if not exists pg_cron with schema pg_catalog;

select cron.unschedule(jobid) from cron.job where jobname = 'timeclock-backups';
select cron.schedule('timeclock-backups', '*/5 * * * *', $$ select private.request_backup_if_needed(); $$);

-- Check it: you should see one row named timeclock-backups.
select jobid, jobname, schedule, active from cron.job where jobname = 'timeclock-backups';
