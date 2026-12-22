-- Vimperial Estates attendance portal. Run once in Supabase > SQL Editor.
create extension if not exists pgcrypto with schema extensions;

-- ============ TABLES ============
create table public.office_settings (
  id                int primary key default 1 check (id = 1),
  latitude          double precision not null default 27.7172,
  longitude         double precision not null default 85.3240,
  radius_m          int not null default 100 check (radius_m > 0),
  max_accuracy_m    int not null default 100 check (max_accuracy_m > 0),
  allowed_ips       text[] not null default '{}',          -- empty = no Wi-Fi/IP check
  shift_start       time not null default '10:00',
  grace_minutes     int not null default 15,
  weekly_off        int[] not null default '{6}',          -- 0=Sunday ... 6=Saturday
  retirement_cap    numeric not null default 500000,
  female_rebate_pct numeric not null default 10
);
insert into public.office_settings (id) values (1);

create table public.employees (
  id               uuid primary key references auth.users(id) on delete restrict,
  full_name        text not null,
  email            text not null,
  role             text not null default 'employee' check (role in ('employee','admin')),
  designation      text,
  basic_salary     numeric(12,2) not null default 0 check (basic_salary >= 0),
  allowances       numeric(12,2) not null default 0 check (allowances >= 0),
  ssf_enrolled     boolean not null default false,
  female_rebate    boolean not null default false,
  joined_on        date not null default ((now() at time zone 'Asia/Kathmandu')::date),
  is_active        boolean not null default true
);

create table public.attendance (
  id                 bigint generated always as identity primary key,
  employee_id        uuid not null references public.employees(id),
  work_date          date not null,
  check_in_at        timestamptz not null,
  check_in_lat       double precision,
  check_in_lng       double precision,
  check_in_accuracy  double precision,
  check_in_distance  double precision,
  check_in_ip        text,
  check_out_at       timestamptz,
  check_out_lat      double precision,
  check_out_lng      double precision,
  check_out_accuracy double precision,
  check_out_distance double precision,
  check_out_ip       text,
  late_minutes       int not null default 0,
  admin_note         text,                                  -- set on manual entries
  unique (employee_id, work_date),
  check (check_out_at is null or check_out_at >= check_in_at)
);

create table public.holidays (
  holiday_date date primary key,
  name         text not null
);

create table public.leaves (
  employee_id uuid not null references public.employees(id),
  leave_date  date not null,
  is_paid     boolean not null default true,
  reason      text,
  primary key (employee_id, leave_date)
);

-- Annual slabs. upper_limit null = no upper limit. Edit every Shrawan.
create table public.tax_slabs (
  upper_limit numeric,
  rate_pct    numeric not null,
  position    int primary key
);
insert into public.tax_slabs (position, upper_limit, rate_pct) values
  (1, 1000000, 1), (2, 1500000, 10), (3, 2500000, 20), (4, 4000000, 27), (5, null, 29);

create table public.payslips (
  id               bigint generated always as identity primary key,
  employee_id      uuid not null references public.employees(id),
  period_label     text not null,
  period_start     date not null,
  period_end       date not null,
  working_days     int not null,
  present_days     int not null,
  paid_leave_days  int not null,
  unpaid_days      int not null,
  missing_checkouts int not null,
  basic_salary     numeric(12,2) not null,
  allowances       numeric(12,2) not null,
  absence_deduction numeric(12,2) not null,
  basic_earned     numeric(12,2) not null,
  allowance_earned numeric(12,2) not null,
  bonus            numeric(12,2) not null default 0,
  ssf_employee     numeric(12,2) not null,
  ssf_employer     numeric(12,2) not null,
  income_tax       numeric(12,2) not null,
  other_deduction  numeric(12,2) not null default 0,
  net_pay          numeric(12,2) generated always as
                   (basic_earned + allowance_earned + bonus - ssf_employee - income_tax - other_deduction) stored,
  note             text,
  status           text not null default 'draft' check (status in ('draft','published')),
  created_at       timestamptz not null default now(),
  unique (employee_id, period_start, period_end),
  check (period_end >= period_start)
);

-- ============ HELPERS ============
create function public.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.employees
                 where id = auth.uid() and role = 'admin' and is_active);
$$;

-- Every new login account gets an employee row automatically.
create function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.employees (id, full_name, email)
  values (new.id, split_part(new.email, '@', 1), new.email);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

create function public.distance_m(lat1 float8, lng1 float8, lat2 float8, lng2 float8)
returns float8 language sql immutable set search_path = '' as $$
  select 2 * 6371000 * asin(least(1, sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2))));
$$;

-- ============ CHECK IN / CHECK OUT ============
-- One function so both actions share the same location rules.
create function public.mark_attendance(p_action text, p_lat float8, p_lng float8, p_accuracy float8)
returns public.attendance
language plpgsql security definer set search_path = '' as $$
declare
  s public.office_settings;
  r public.attendance;
  v_uid uuid := auth.uid();
  v_local timestamp := now() at time zone 'Asia/Kathmandu';
  v_dist float8;
  v_ip text := nullif(current_setting('request.headers', true), '')::json ->> 'cf-connecting-ip';
  v_late int;
begin
  if not exists (select 1 from public.employees where id = v_uid and is_active) then
    raise exception 'Your account is not active.';
  end if;
  if p_action is null or p_action not in ('in','out') then
    raise exception 'Unknown action.';
  end if;
  if p_lat is null or p_lng is null or p_accuracy is null
     or not (p_lat between -90 and 90) or not (p_lng between -180 and 180)
     or not (p_accuracy >= 0) then
    raise exception 'Location is missing or invalid.';
  end if;

  select * into s from public.office_settings where id = 1;

  if p_accuracy > s.max_accuracy_m then
    raise exception 'GPS is too weak (accurate to % m). Turn on precise location and try near a window.', round(p_accuracy);
  end if;
  v_dist := public.distance_m(p_lat, p_lng, s.latitude, s.longitude);
  if v_dist > s.radius_m then
    raise exception 'You are % m from the office. The limit is % m.', round(v_dist), s.radius_m;
  end if;
  if cardinality(s.allowed_ips) > 0 and (v_ip is null or not v_ip = any (s.allowed_ips)) then
    raise exception 'Connect to the office Wi-Fi and try again.';
  end if;

  if p_action = 'in' then
    v_late := greatest(0, floor(extract(epoch from (v_local::time - s.shift_start)) / 60))::int;
    if v_late <= s.grace_minutes then v_late := 0; end if;
    insert into public.attendance (employee_id, work_date, check_in_at, check_in_lat, check_in_lng,
                                   check_in_accuracy, check_in_distance, check_in_ip, late_minutes)
    values (v_uid, v_local::date, now(), p_lat, p_lng, p_accuracy, v_dist, v_ip, v_late)
    on conflict (employee_id, work_date) do nothing
    returning * into r;
    if r.id is null then raise exception 'You have already checked in today.'; end if;
  else
    update public.attendance set check_out_at = now(), check_out_lat = p_lat, check_out_lng = p_lng,
           check_out_accuracy = p_accuracy, check_out_distance = v_dist, check_out_ip = v_ip
     where employee_id = v_uid and work_date = v_local::date and check_out_at is null
    returning * into r;
    if r.id is null then raise exception 'No open check-in found for today.'; end if;
  end if;
  return r;
end $$;

-- ============ ADMIN: manual entry (site visits, forgotten check-outs) ============
-- Times are Nepal local time.
create function public.admin_set_attendance(p_employee uuid, p_date date, p_in time, p_out time, p_note text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.is_admin() then raise exception 'Admins only.'; end if;
  if coalesce(trim(p_note), '') = '' then raise exception 'Write a reason for the manual entry.'; end if;
  insert into public.attendance (employee_id, work_date, check_in_at, check_out_at, admin_note)
  values (p_employee, p_date,
          (p_date + p_in) at time zone 'Asia/Kathmandu',
          (p_date + p_out) at time zone 'Asia/Kathmandu', trim(p_note))
  on conflict (employee_id, work_date) do update
    set check_in_at = excluded.check_in_at, check_out_at = excluded.check_out_at,
        admin_note = excluded.admin_note, late_minutes = 0;
end $$;

-- ============ PAYROLL ============
create function public.annual_tax(p_taxable numeric, p_ssf boolean)
returns numeric language sql stable set search_path = '' as $$
  select coalesce(sum(
    greatest(0, least(p_taxable, coalesce(upper_limit, p_taxable)) - lower_limit)
    * case when p_ssf and position = 1 then 0 else rate_pct end / 100), 0)
  from (select position, upper_limit, rate_pct,
               coalesce(lag(upper_limit) over (order by position), 0) as lower_limit
        from public.tax_slabs) t;
$$;

-- Creates or refreshes DRAFT payslips. Published ones are never touched.
-- Note: refreshing a draft resets bonus, other deduction, tax edits and note.
create function public.generate_payslips(p_label text, p_start date, p_end date)
returns int language plpgsql security definer set search_path = '' as $$
declare
  s public.office_settings;
  e public.employees;
  v_work date[];
  v_total int; v_present int; v_leave int; v_missing int; v_unpaid int;
  v_gross numeric; v_deduct numeric; v_factor numeric;
  v_basic numeric; v_allow numeric; v_ssf_ee numeric; v_ssf_er numeric;
  v_assess numeric; v_retire numeric; v_tax numeric;
  v_count int := 0; v_rows int;
begin
  if not public.is_admin() then raise exception 'Admins only.'; end if;
  if coalesce(trim(p_label), '') = '' then raise exception 'Give the period a name.'; end if;
  if p_start is null or p_end is null or p_end < p_start or p_end - p_start > 40 then
    raise exception 'Choose a valid period of one month.';
  end if;
  if p_end > (now() at time zone 'Asia/Kathmandu')::date then
    raise exception 'The period has not ended yet.';
  end if;
  if exists (select 1 from public.payslips
             where daterange(period_start, period_end, '[]') && daterange(p_start, p_end, '[]')
               and (period_start, period_end) <> (p_start, p_end)) then
    raise exception 'These dates overlap another payroll period.';
  end if;

  select * into s from public.office_settings where id = 1;

  select coalesce(array_agg(d::date), '{}') into v_work
    from generate_series(p_start, p_end, interval '1 day') d
   where not (extract(dow from d)::int = any (s.weekly_off))
     and d::date not in (select holiday_date from public.holidays);
  v_total := cardinality(v_work);
  if v_total = 0 then raise exception 'No working days in this period.'; end if;

  for e in select * from public.employees
            where is_active and basic_salary > 0 and joined_on <= p_end loop
    select count(*), count(*) filter (where check_out_at is null)
      into v_present, v_missing
      from public.attendance
     where employee_id = e.id and work_date = any (v_work) and work_date >= e.joined_on;

    select count(*) into v_leave from public.leaves l
     where l.employee_id = e.id and l.is_paid and l.leave_date = any (v_work)
       and l.leave_date >= e.joined_on
       and not exists (select 1 from public.attendance a
                       where a.employee_id = e.id and a.work_date = l.leave_date);

    v_unpaid := v_total - v_present - v_leave;
    v_factor := (v_total - v_unpaid)::numeric / v_total;
    v_gross  := e.basic_salary + e.allowances;
    v_basic  := round(e.basic_salary * v_factor, 2);
    v_allow  := round(e.allowances * v_factor, 2);
    v_deduct := v_gross - v_basic - v_allow;

    v_ssf_ee := case when e.ssf_enrolled then round(v_basic * 0.11, 2) else 0 end;
    v_ssf_er := case when e.ssf_enrolled then round(v_basic * 0.20, 2) else 0 end;

    -- Estimate: annualise this month, deduct retirement contribution, apply slabs.
    v_assess := (v_basic + v_allow + v_ssf_er) * 12;
    v_retire := least((v_ssf_ee + v_ssf_er) * 12, v_assess / 3, s.retirement_cap);
    v_tax := public.annual_tax(v_assess - v_retire, e.ssf_enrolled);
    if e.female_rebate then v_tax := v_tax * (1 - s.female_rebate_pct / 100); end if;

    insert into public.payslips (employee_id, period_label, period_start, period_end,
      working_days, present_days, paid_leave_days, unpaid_days, missing_checkouts,
      basic_salary, allowances, absence_deduction, basic_earned, allowance_earned,
      ssf_employee, ssf_employer, income_tax)
    values (e.id, trim(p_label), p_start, p_end,
      v_total, v_present, v_leave, v_unpaid, v_missing,
      e.basic_salary, e.allowances, v_deduct, v_basic, v_allow,
      v_ssf_ee, v_ssf_er, round(v_tax / 12, 2))
    on conflict (employee_id, period_start, period_end) do update set
      period_label = excluded.period_label, working_days = excluded.working_days,
      present_days = excluded.present_days, paid_leave_days = excluded.paid_leave_days,
      unpaid_days = excluded.unpaid_days, missing_checkouts = excluded.missing_checkouts,
      basic_salary = excluded.basic_salary, allowances = excluded.allowances,
      absence_deduction = excluded.absence_deduction, basic_earned = excluded.basic_earned,
      allowance_earned = excluded.allowance_earned, ssf_employee = excluded.ssf_employee,
      ssf_employer = excluded.ssf_employer, income_tax = excluded.income_tax,
      bonus = 0, other_deduction = 0, note = null
    where public.payslips.status = 'draft';
    get diagnostics v_rows = row_count;
    v_count := v_count + v_rows;
  end loop;
  return v_count;
end $$;

-- ============ SECURITY ============
alter table public.office_settings enable row level security;
alter table public.employees       enable row level security;
alter table public.attendance      enable row level security;
alter table public.holidays        enable row level security;
alter table public.leaves          enable row level security;
alter table public.tax_slabs       enable row level security;
alter table public.payslips        enable row level security;

-- Start from nothing, then grant only what is needed.
revoke all on public.office_settings, public.employees, public.attendance, public.holidays,
  public.leaves, public.tax_slabs, public.payslips from anon, authenticated;

grant select, update                 on public.office_settings to authenticated;
grant select, update                 on public.employees       to authenticated;
grant select                         on public.attendance      to authenticated;
grant select, insert, update, delete on public.holidays        to authenticated;
grant select, insert, update, delete on public.leaves          to authenticated;
grant select                         on public.tax_slabs       to authenticated;
grant select, delete                 on public.payslips        to authenticated;
grant update (bonus, other_deduction, income_tax, note, status) on public.payslips to authenticated;

create policy "admin reads settings"  on public.office_settings for select to authenticated using (public.is_admin());
create policy "admin edits settings"  on public.office_settings for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "read own or admin"     on public.employees for select to authenticated using (id = auth.uid() or public.is_admin());
create policy "admin edits employees" on public.employees for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "read own or admin"     on public.attendance for select to authenticated using (employee_id = auth.uid() or public.is_admin());

create policy "everyone reads"        on public.holidays for select to authenticated using (true);
create policy "admin manages"         on public.holidays for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "read own or admin"     on public.leaves for select to authenticated using (employee_id = auth.uid() or public.is_admin());
create policy "admin manages"         on public.leaves for all to authenticated using (public.is_admin()) with check (public.is_admin());

create policy "admin reads"           on public.tax_slabs for select to authenticated using (public.is_admin());

create policy "own published or admin" on public.payslips for select to authenticated
  using ((employee_id = auth.uid() and status = 'published') or public.is_admin());
create policy "admin edits drafts"    on public.payslips for update to authenticated
  using (public.is_admin() and status = 'draft') with check (public.is_admin());
create policy "admin deletes drafts"  on public.payslips for delete to authenticated
  using (public.is_admin() and status = 'draft');

revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.is_admin()                                              to authenticated;
grant execute on function public.mark_attendance(text, float8, float8, float8)           to authenticated;
grant execute on function public.admin_set_attendance(uuid, date, time, time, text)      to authenticated;
grant execute on function public.generate_payslips(text, date, date)                     to authenticated;
