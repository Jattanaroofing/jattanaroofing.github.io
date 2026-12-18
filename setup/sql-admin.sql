-- =====================================================================
--  ONE-TIME: create the first administrator (you).
--  Run in Supabase:  SQL Editor  ->  New query  ->  paste  ->  edit the 2 values  ->  Run
--
--  * Only the project owner can run this (it lives in the private schema and
--    no website user, signed in or not, has permission to call it).
--  * It refuses to run if an active administrator already exists.
--  * Your email is NOT stored in any code — only in your database.
--  * Afterwards, add other admins from inside the app (Team -> Make admin).
-- =====================================================================

select private.bootstrap_first_admin(
  'YOUR.GMAIL.ADDRESS@gmail.com',   -- <- the Google account you will sign in with
  'Your Full Name'                  -- <- your name as it should appear in the app
);

-- Expected result: one row with a long id (your permanent employee id).
-- Then open the website, tap "Continue with Google", and sign in with that account.
