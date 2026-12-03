# PPM Production Item Tracking (individual deployment)

Group 3's Production Item Tracking app, configured for my own Supabase database and deployed on Vercel.

## How it is built

- `index.html`: the app. It calls `/api/rpc/<function>` on the same site and contains no database URL or key.
- `api/rpc/[fn].js`: a Vercel serverless function that forwards only the six PPM functions the app uses to Supabase.
- `api/health.js`: `GET /api/health` confirms the deployment can reach the database (row counts and server time only).
- The database URL and key are read from Vercel environment variables. They are not in this repository.

## Configure

In Vercel > Project > Settings > Environment Variables, add:

| Name | Value |
|---|---|
| `SUPABASE_URL` | `https://<project-ref>.supabase.co` |
| `SUPABASE_KEY` | the Supabase publishable key (`sb_publishable_...`) |

Then redeploy. Business rules are enforced inside the database (SECURITY DEFINER functions).

## My database (Brendan Kiaaina)

My Supabase project stores the class's consolidated ERD in the `ppm` schema (employee, production_order, production_item, routing_step, operation_activity, inspection, ...). Run `sql/11_individual_db_functions.sql` once in the Supabase SQL Editor. It creates the same six functions the app calls (`ppm_get_employee`, `ppm_get_item`, `ppm_items_today`, `ppm_start_operation`, `ppm_finish_operation`, `ppm_record_inspection`) plus `ppm_health`, on top of those tables, with the group's business rules. Scripts 09 and 10 are for the original table layout and are not run on my database. The app code (`index.html`, `api/`) is unchanged.
