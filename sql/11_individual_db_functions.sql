-- 11: Part B (individual). The app's database functions for MY database.
--
-- My Supabase project uses the class's consolidated ERD as physical tables
-- (schema ppm: employee, production_order, production_item, routing_step,
-- operation_activity, inspection, ...). Scripts 01-10 were written for a
-- different table layout, so this script creates the same six functions the
-- app calls (same names, parameters and JSON results) on top of my tables.
-- index.html and api/ are unchanged. The group's business rules are kept:
--   BR1  Only items whose production order is Released can be worked on.
--   BR2  Operations are done in routing sequence; the next one starts only
--        when the previous one is done (and has passed inspection if required).
--   BR3  An operation can't be started twice or restarted once finished.
--   BR4  Only the employee who started an operation can finish it.
--   BR5  Inspectors record Pass/Fail on operations that require inspection;
--        they don't start or finish operations, and operators don't inspect.
--   BR6  A failed inspection puts the item on hold (no further work).
--   BR7  Start, finish and inspection times are set by the database clock.
-- Times are stored as UTC (timestamp without time zone) and returned with a
-- UTC offset so the browser shows them in local time.
-- Safe to run more than once (create or replace). Does not delete anything.

-- ---------- helpers ----------
create or replace function ppm.app_ts(p timestamp)
returns timestamptz language sql immutable set search_path = '' as $$
    select p at time zone 'UTC'
$$;

create or replace function ppm.app_fmt_time(p timestamp)
returns text language sql stable set search_path = '' as $$
    select to_char((p at time zone 'UTC') at time zone 'America/Los_Angeles', 'HH24:MI')
$$;

create or replace function ppm.app_is_inspector(p_role text)
returns boolean language sql immutable set search_path = '' as $$
    select coalesce(p_role, '') ilike '%inspector%'
$$;

create or replace function ppm.app_find_employee(p_employee_code text)
returns ppm.employee language plpgsql stable security definer set search_path = '' as $$
declare e ppm.employee;
begin
    select * into e from ppm.employee where upper(employee_id) = upper(trim(coalesce(p_employee_code, '')));
    if not found then
        raise exception 'Employee ID not found'
            using errcode = 'PT404',
                  detail = format('No employee has the ID %s. Nothing was recorded.', coalesce(nullif(trim(p_employee_code), ''), '(blank)')),
                  hint = 'Scan your badge again, or type the ID exactly as printed. Still not found: ask your supervisor.';
    end if;
    return e;
end $$;

-- Status of every routing step for one item (latest attempt per step).
create or replace function ppm.app_item_steps(p_item_id integer)
returns table (
    routing_step_id integer, sequence_no integer, operation_code text, operation_name text,
    inspection_required boolean, status text, activity_id integer, attempt_no integer,
    start_time timestamp, end_time timestamp, employee_id text, employee_name text,
    inspection_result text, inspected_at timestamp, inspector_name text)
language sql stable security definer set search_path = '' as $$
    select rs.routing_step_id, rs.sequence_no, o.operation_id::text, o.operation_name::text,
           rs.requires_inspection,
           case when a.activity_id is null then 'Not started'
                when a.end_time is null then 'In progress'
                when i.result = 'Fail' then 'Failed inspection'
                when rs.requires_inspection and i.result is null then 'Awaiting inspection'
                else 'Done' end,
           a.activity_id, a.attempt_no, a.start_time, a.end_time,
           a.employee_id::text, e.employee_name::text,
           i.result::text, i.inspection_time, ie.employee_name::text
    from ppm.production_item pi
    join ppm.production_order po on po.production_order_id = pi.production_order_id
    join ppm.routing_step rs on rs.routing_id = po.routing_id
    join ppm.operation o on o.operation_id = rs.operation_id
    left join lateral (
        select x.* from ppm.operation_activity x
        where x.production_item_id = pi.production_item_id and x.routing_step_id = rs.routing_step_id
        order by x.attempt_no desc, x.start_time desc limit 1) a on true
    left join ppm.employee e on e.employee_id = a.employee_id
    left join lateral (
        select y.* from ppm.inspection y where y.activity_id = a.activity_id
        order by y.inspection_time desc, y.inspection_id desc limit 1) i on true
    left join ppm.employee ie on ie.employee_id = i.inspector_id
    where pi.production_item_id = p_item_id
    order by rs.sequence_no
$$;

-- Finds an item by barcode and locks it (so two people can't record on it at the same moment).
create or replace function ppm.app_lock_item(p_barcode text)
returns ppm.production_item language plpgsql security definer set search_path = '' as $$
declare v ppm.production_item;
begin
    select * into v from ppm.production_item where barcode = upper(trim(coalesce(p_barcode, ''))) for update;
    if not found then
        raise exception 'Item not found'
            using errcode = 'PT404',
                  detail = format('No production item has the ID %s. Nothing was saved.', coalesce(nullif(trim(p_barcode), ''), '(blank)')),
                  hint = 'Check the number digit by digit, or scan again. Still not found: set the item aside and tell your supervisor.';
    end if;
    return v;
end $$;

-- BR1
create or replace function ppm.app_check_released(p_order_id text)
returns void language plpgsql stable security definer set search_path = '' as $$
declare v_status text;
begin
    select order_status into v_status from ppm.production_order where production_order_id = p_order_id;
    if v_status is distinct from 'Released' then
        raise exception 'Order % is not open for work', p_order_id
            using errcode = 'PT409',
                  detail = format('The order status is %s. Work can''t be recorded on this order right now.', coalesce(v_status, 'unknown')),
                  hint = 'Set the item aside and ask your supervisor.';
    end if;
end $$;

-- ---------- 1. sign in ----------
create or replace function public.ppm_get_employee(p_employee_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare e ppm.employee;
begin
    e := ppm.app_find_employee(p_employee_code);
    return jsonb_build_object('code', e.employee_id,
                              'name', e.employee_name,
                              'role', case when ppm.app_is_inspector(e.role) then 'Inspector' else e.role end);
end $$;

-- ---------- 2. item lookup ----------
create or replace function public.ppm_get_item(p_barcode text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
    v_item ppm.production_item;
    v_current integer; v_done integer; v_total integer; v_failed boolean; v_started boolean;
    v_last jsonb; v_result jsonb;
begin
    select * into v_item from ppm.production_item where barcode = upper(trim(coalesce(p_barcode, '')));
    if not found then
        raise exception 'Item not found'
            using errcode = 'PT404',
                  detail = format('No production item has the ID %s. Nothing was recorded.', coalesce(nullif(trim(p_barcode), ''), '(blank)')),
                  hint = 'Check the number digit by digit, or scan again. Still not found: set the item aside and tell your supervisor.';
    end if;

    select min(st.sequence_no) filter (where st.status <> 'Done'),
           count(*) filter (where st.status = 'Done'), count(*),
           coalesce(bool_or(st.status = 'Failed inspection'), false),
           coalesce(bool_or(st.status <> 'Not started'), false)
      into v_current, v_done, v_total, v_failed, v_started
    from ppm.app_item_steps(v_item.production_item_id) st;

    select to_jsonb(ev) into v_last from (
        select rs.sequence_no, o.operation_name as operation, 'started' as event, ppm.app_ts(a.start_time) as at, e.employee_name as by
        from ppm.operation_activity a
        join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
        join ppm.operation o on o.operation_id = rs.operation_id
        join ppm.employee e on e.employee_id = a.employee_id
        where a.production_item_id = v_item.production_item_id
        union all
        select rs.sequence_no, o.operation_name, 'finished', ppm.app_ts(a.end_time), e.employee_name
        from ppm.operation_activity a
        join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
        join ppm.operation o on o.operation_id = rs.operation_id
        join ppm.employee e on e.employee_id = a.employee_id
        where a.production_item_id = v_item.production_item_id and a.end_time is not null
        union all
        select rs.sequence_no, o.operation_name, 'inspection ' || lower(i.result) || 'ed', ppm.app_ts(i.inspection_time), e.employee_name
        from ppm.inspection i
        join ppm.operation_activity a on a.activity_id = i.activity_id
        join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
        join ppm.operation o on o.operation_id = rs.operation_id
        join ppm.employee e on e.employee_id = i.inspector_id
        where a.production_item_id = v_item.production_item_id
        order by 4 desc limit 1) ev;

    select jsonb_build_object(
        'barcode', v_item.barcode,
        'product_code', it.item_code,
        'product_name', it.item_name,
        'routing_revision', r.revision_no,
        'routing_name', it.item_name || ' rev ' || r.revision_no,
        'production_order', po.production_order_id,
        'order_status', po.order_status,
        'order_quantity', po.quantity_planned,
        'steps_done', v_done,
        'steps_total', v_total,
        'item_status', case when v_current is null then 'Completed'
                            when v_failed then 'On hold'
                            when v_started then 'In progress'
                            else 'Not started' end,
        'current_sequence', v_current,
        'last_stage', v_last,
        'operations', coalesce((
            select jsonb_agg(jsonb_build_object(
                'sequence_no', st.sequence_no, 'operation_code', st.operation_code, 'operation', st.operation_name,
                'inspection_required', st.inspection_required, 'status', st.status,
                'is_current', st.sequence_no = v_current,
                'attempt_no', st.attempt_no, 'start_time', ppm.app_ts(st.start_time), 'end_time', ppm.app_ts(st.end_time),
                'employee_code', st.employee_id, 'employee', st.employee_name,
                'inspection_result', st.inspection_result, 'inspected_at', ppm.app_ts(st.inspected_at), 'inspector', st.inspector_name
            ) order by st.sequence_no)
            from ppm.app_item_steps(v_item.production_item_id) st), '[]'::jsonb),
        'history', coalesce((
            select jsonb_agg(jsonb_build_object(
                'sequence_no', rs.sequence_no, 'operation', o.operation_name, 'attempt_no', a.attempt_no,
                'start_time', ppm.app_ts(a.start_time), 'end_time', ppm.app_ts(a.end_time),
                'employee', e.employee_name, 'employee_code', e.employee_id,
                'inspection_result', i.result, 'inspected_at', ppm.app_ts(i.inspection_time), 'inspector', ie.employee_name
            ) order by a.start_time)
            from ppm.operation_activity a
            join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
            join ppm.operation o on o.operation_id = rs.operation_id
            join ppm.employee e on e.employee_id = a.employee_id
            left join lateral (select y.* from ppm.inspection y where y.activity_id = a.activity_id
                               order by y.inspection_time desc, y.inspection_id desc limit 1) i on true
            left join ppm.employee ie on ie.employee_id = i.inspector_id
            where a.production_item_id = v_item.production_item_id), '[]'::jsonb)
    ) into v_result
    from ppm.production_order po
    join ppm.routing r on r.routing_id = po.routing_id
    join ppm.item it on it.item_id = r.item_id
    where po.production_order_id = v_item.production_order_id;

    return v_result;
end $$;

-- ---------- 3. items this employee worked on today ----------
create or replace function public.ppm_items_today(p_employee_code text)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare e ppm.employee; v jsonb;
begin
    e := ppm.app_find_employee(p_employee_code);
    select coalesce(jsonb_agg(jsonb_build_object('barcode', x.barcode, 'product_name', x.product_name,
                                                 'sequence_no', x.sequence_no, 'operation', x.operation,
                                                 'at', ppm.app_ts(x.at)) order by x.at desc), '[]'::jsonb)
      into v
    from (
        select distinct on (ev.barcode) ev.*
        from (
            select pi.barcode, it.item_name as product_name, rs.sequence_no, o.operation_name as operation,
                   coalesce(a.end_time, a.start_time) as at
            from ppm.operation_activity a
            join ppm.production_item pi on pi.production_item_id = a.production_item_id
            join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
            join ppm.routing r on r.routing_id = rs.routing_id
            join ppm.item it on it.item_id = r.item_id
            join ppm.operation o on o.operation_id = rs.operation_id
            where a.employee_id = e.employee_id
            union all
            select pi.barcode, it.item_name, rs.sequence_no, o.operation_name, i.inspection_time
            from ppm.inspection i
            join ppm.operation_activity a on a.activity_id = i.activity_id
            join ppm.production_item pi on pi.production_item_id = a.production_item_id
            join ppm.routing_step rs on rs.routing_step_id = a.routing_step_id
            join ppm.routing r on r.routing_id = rs.routing_id
            join ppm.item it on it.item_id = r.item_id
            join ppm.operation o on o.operation_id = rs.operation_id
            where i.inspector_id = e.employee_id
        ) ev
        where (ev.at at time zone 'UTC' at time zone 'America/Los_Angeles')::date
              = (now() at time zone 'America/Los_Angeles')::date
        order by ev.barcode, ev.at desc
    ) x;
    return v;
end $$;

-- ---------- 4. start an operation ----------
create or replace function public.ppm_start_operation(p_barcode text, p_sequence_no integer, p_employee_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
    e ppm.employee; v_item ppm.production_item; s record; cur record; v_between text; v_row ppm.operation_activity;
begin
    e := ppm.app_find_employee(p_employee_code);
    if ppm.app_is_inspector(e.role) then                                   -- BR5
        raise exception 'Inspectors record inspections, not operations'
            using errcode = 'PT409', detail = 'Nothing was saved.', hint = 'Ask an operator to start this operation.';
    end if;

    v_item := ppm.app_lock_item(p_barcode);
    perform ppm.app_check_released(v_item.production_order_id);           -- BR1

    select * into s from ppm.app_item_steps(v_item.production_item_id) st where st.sequence_no = p_sequence_no;
    if not found then
        raise exception 'Op % is not on this item''s routing', p_sequence_no
            using errcode = 'PT404', detail = 'Nothing was saved.', hint = 'Pick an operation from the list.';
    end if;

    if s.status = 'In progress' then                                       -- BR3
        raise exception 'Op % % is already in progress', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Started at %s by %s. It can''t be started twice.', ppm.app_fmt_time(s.start_time), s.employee_name),
                  hint = 'Nothing to do. Finish it when the work is done.';
    elsif s.status <> 'Not started' then
        raise exception 'Op % % is already finished', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Finished at %s by %s. It can''t be started again.', ppm.app_fmt_time(s.end_time), s.employee_name),
                  hint = 'Nothing to do. If the record is wrong, ask a supervisor to correct it.';
    end if;

    select * into cur from ppm.app_item_steps(v_item.production_item_id) st
     where st.status <> 'Done' order by st.sequence_no limit 1;

    if cur.sequence_no <> p_sequence_no then                               -- BR2 / BR6
        if cur.status = 'Awaiting inspection' then
            raise exception 'Op % % needs inspection first', cur.sequence_no, cur.operation_name
                using errcode = 'PT409',
                      detail = format('Op %s must pass inspection before Op %s can start. Nothing was saved.', cur.sequence_no, p_sequence_no),
                      hint = 'Ask an inspector to check the item. You''ll be able to continue once it passes.';
        elsif cur.status = 'Failed inspection' then
            raise exception 'Op % % failed inspection', cur.sequence_no, cur.operation_name
                using errcode = 'PT409',
                      detail = format('It failed inspection at %s, so this item is on hold. Nothing was saved.', ppm.app_fmt_time(cur.inspected_at)),
                      hint = 'Don''t work on the item. Set it aside and tell your supervisor.';
        end if;

        select case when count(*) = 0 then ''
                    when count(*) = 1 then format(' and Op %s %s hasn''t started', min(st.sequence_no), min(st.operation_name))
                    else format(' and %s later operations haven''t started', count(*)) end
          into v_between
        from ppm.app_item_steps(v_item.production_item_id) st
        where st.sequence_no > cur.sequence_no and st.sequence_no < p_sequence_no;

        raise exception 'Op % % can''t start yet', s.sequence_no, s.operation_name
            using errcode = 'PT409',
                  detail = format('Operations must be done in order. Op %s %s %s%s. Nothing was saved.',
                                  cur.sequence_no, cur.operation_name,
                                  case cur.status when 'In progress' then 'is still in progress' else 'hasn''t started' end,
                                  v_between),
                  hint = format('%s Op %s %s first. If a step was done but not recorded, tell your supervisor.',
                                case cur.status when 'In progress' then 'Finish' else 'Start' end,
                                cur.sequence_no, cur.operation_name);
    end if;

    insert into ppm.operation_activity (production_item_id, routing_step_id, employee_id, attempt_no, start_time, activity_status)
    values (v_item.production_item_id, s.routing_step_id, e.employee_id, 1, now() at time zone 'UTC', 'In Progress')   -- BR7
    returning * into v_row;

    return jsonb_build_object('event', 'started', 'activity_id', v_row.activity_id, 'barcode', v_item.barcode,
                              'sequence_no', p_sequence_no, 'operation', s.operation_name, 'attempt_no', v_row.attempt_no,
                              'employee', e.employee_name, 'employee_code', e.employee_id, 'time', ppm.app_ts(v_row.start_time));
end $$;

-- ---------- 5. finish an operation ----------
create or replace function public.ppm_finish_operation(p_barcode text, p_sequence_no integer, p_employee_code text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e ppm.employee; v_item ppm.production_item; s record; v_row ppm.operation_activity;
begin
    e := ppm.app_find_employee(p_employee_code);
    if ppm.app_is_inspector(e.role) then                                   -- BR5
        raise exception 'Inspectors record inspections, not operations'
            using errcode = 'PT409', detail = 'Nothing was saved.', hint = 'Ask the operator who started it to finish it.';
    end if;

    v_item := ppm.app_lock_item(p_barcode);
    perform ppm.app_check_released(v_item.production_order_id);           -- BR1

    select * into s from ppm.app_item_steps(v_item.production_item_id) st where st.sequence_no = p_sequence_no;
    if not found then
        raise exception 'Op % is not on this item''s routing', p_sequence_no
            using errcode = 'PT404', detail = 'Nothing was saved.', hint = 'Pick an operation from the list.';
    end if;

    if s.status = 'Not started' then
        raise exception 'Op % % hasn''t been started', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = 'An operation has to be started before it can be finished. Nothing was saved.',
                  hint = format('Start Op %s first.', s.sequence_no);
    elsif s.status <> 'In progress' then                                   -- BR3
        raise exception 'Op % % is already finished', s.sequence_no, s.operation_name
            using errcode = 'PT409', detail = format('Finished at %s by %s. It can''t be finished twice.', ppm.app_fmt_time(s.end_time), s.employee_name),
                  hint = 'Nothing to do. If the record is wrong, ask a supervisor to correct it.';
    end if;

    if s.employee_id <> e.employee_id then                                 -- BR4
        raise exception 'Only % can finish Op %', s.employee_name, s.sequence_no
            using errcode = 'PT409',
                  detail = format('Op %s %s was started by %s at %s. Nothing was saved.', s.sequence_no, s.operation_name, s.employee_name, ppm.app_fmt_time(s.start_time)),
                  hint = format('Ask %s to finish it. If they''ve left, tell your supervisor.', s.employee_name);
    end if;

    update ppm.operation_activity
       set end_time = greatest(now() at time zone 'UTC', start_time), activity_status = 'Completed'   -- BR7
     where activity_id = s.activity_id
    returning * into v_row;

    return jsonb_build_object('event', 'finished', 'activity_id', v_row.activity_id, 'barcode', v_item.barcode,
                              'sequence_no', p_sequence_no, 'operation', s.operation_name, 'attempt_no', v_row.attempt_no,
                              'employee', e.employee_name, 'employee_code', e.employee_id, 'time', ppm.app_ts(v_row.end_time));
end $$;

-- ---------- 6. record an inspection result ----------
create or replace function public.ppm_record_inspection(p_barcode text, p_sequence_no integer, p_employee_code text, p_result text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare e ppm.employee; v_item ppm.production_item; s record; v_result text; v_row ppm.inspection;
begin
    e := ppm.app_find_employee(p_employee_code);
    if not ppm.app_is_inspector(e.role) then                               -- BR5
        raise exception 'Only inspectors can record inspections'
            using errcode = 'PT409', detail = format('You''re signed in as %s (%s). Nothing was saved.', e.employee_name, e.role),
                  hint = 'Ask an inspector to check the item.';
    end if;

    v_result := initcap(trim(coalesce(p_result, '')));
    if v_result not in ('Pass', 'Fail') then
        raise exception 'Choose Pass or Fail'
            using errcode = 'PT400', detail = 'The inspection result must be Pass or Fail. Nothing was saved.', hint = 'Choose Pass or Fail.';
    end if;

    v_item := ppm.app_lock_item(p_barcode);

    select * into s from ppm.app_item_steps(v_item.production_item_id) st where st.sequence_no = p_sequence_no;
    if not found then
        raise exception 'Op % is not on this item''s routing', p_sequence_no
            using errcode = 'PT404', detail = 'Nothing was saved.', hint = 'Pick an operation from the list.';
    end if;
    if s.status <> 'Awaiting inspection' then
        raise exception 'Op % % isn''t waiting for inspection', s.sequence_no, s.operation_name
            using errcode = 'PT409',
                  detail = format('Its status is %s. Only finished operations that require inspection can be inspected, once. Nothing was saved.', lower(s.status)),
                  hint = 'Pick the operation marked Awaiting inspection.';
    end if;

    insert into ppm.inspection (activity_id, inspector_id, inspection_time, result)
    values (s.activity_id, e.employee_id, greatest(now() at time zone 'UTC', s.end_time), v_result)                   -- BR7
    returning * into v_row;

    return jsonb_build_object('event', 'inspection ' || lower(v_result) || 'ed', 'inspection_id', v_row.inspection_id,
                              'barcode', v_item.barcode, 'sequence_no', p_sequence_no, 'operation', s.operation_name,
                              'attempt_no', s.attempt_no, 'result', v_result,
                              'employee', e.employee_name, 'employee_code', e.employee_id, 'time', ppm.app_ts(v_row.inspection_time));
end $$;

-- ---------- read-only connectivity check for /api/health ----------
create or replace function public.ppm_health()
returns jsonb language sql stable security definer set search_path = '' as $$
    select jsonb_build_object(
        'database', current_database(),
        'server_time', now(),
        'production_items', (select count(*) from ppm.production_item),
        'production_orders', (select count(*) from ppm.production_order),
        'employees', (select count(*) from ppm.employee),
        'operation_activities', (select count(*) from ppm.operation_activity),
        'inspections', (select count(*) from ppm.inspection));
$$;

-- Only the app's API key role may call the seven public functions; helpers are not callable from the API.
revoke all on function public.ppm_get_employee(text), public.ppm_get_item(text), public.ppm_items_today(text),
                       public.ppm_start_operation(text, integer, text), public.ppm_finish_operation(text, integer, text),
                       public.ppm_record_inspection(text, integer, text, text), public.ppm_health() from public;
grant execute on function public.ppm_get_employee(text), public.ppm_get_item(text), public.ppm_items_today(text),
                          public.ppm_start_operation(text, integer, text), public.ppm_finish_operation(text, integer, text),
                          public.ppm_record_inspection(text, integer, text, text), public.ppm_health() to anon, authenticated;

-- ---------- test data for the group's rule "work only on Released orders" ----------
-- PO3-201, 202, 203 and 205 are open for work; PO3-204 stays Planned to test the rule.
update ppm.production_order set order_status = 'Released'
 where production_order_id in ('PO3-201', 'PO3-202', 'PO3-203', 'PO3-205');
update ppm.production_order set order_status = 'Planned' where production_order_id = 'PO3-204';

-- Check: each test item, its order status and what the app will show.
select pi.barcode, po.production_order_id, po.order_status,
       (public.ppm_get_item(pi.barcode))->>'item_status' as item_status,
       (public.ppm_get_item(pi.barcode))->>'current_sequence' as next_op
from ppm.production_item pi
join ppm.production_order po on po.production_order_id = pi.production_order_id
where pi.barcode like 'PI3-%'
order by pi.barcode;
