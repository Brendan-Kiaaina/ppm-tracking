# PPM Production Item Tracking

A class project web app for Pacific Precision Manufacturing (Group 3).
Look up a production item by its barcode, see its routing operations and their status,
and record operation starts, finishes and inspections in the Supabase (PostgreSQL) database.

**Live app:** https://larayuan00.github.io/ppm-tracking/

## Try it
- Sign in with a sample badge: Assembly Cell `EMP-0101`, `EMP-0102` · Test Lab `EMP-0103` ·
  Packaging `EMP-0104` · inspectors `EMP-0201`, `EMP-0202`.
- Enter an item ID from `PI-2026-000001` to `PI-2026-000029`.

All rules (operation order, inspections, order must be released, only the starter can finish)
are checked inside the database. The page uses Supabase's public key and can only call the
`ppm_*` database functions; the tables themselves are not readable from the web.
