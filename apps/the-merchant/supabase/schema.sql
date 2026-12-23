-- THE MERCHANT — products expiry tracker schema
-- Run in Supabase → SQL Editor (or apply as a migration).

create table if not exists public.profiles (
  id uuid primary key references auth.users on delete cascade,
  name text,
  email text,
  role text default 'Staff',
  plan text default 'free'
);

-- Existing projects: reconcile column names without dropping anything.
-- Some deployments created this table with full_name instead of name.
alter table public.profiles add column if not exists name text;
alter table public.profiles add column if not exists email text;
alter table public.profiles add column if not exists full_name text;
alter table public.profiles add column if not exists role text default 'Staff';
alter table public.profiles add column if not exists plan text default 'free';

create table if not exists public.products (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  size text,
  barcode text,
  quantity int default 1,
  expiry_date date not null,
  -- in-stock | active            → on the shelf
  -- sold | trashed | stock-out    → closed out (history)
  status text default 'in-stock',
  created_by uuid references auth.users on delete set null,
  updated_by text  -- email of whoever last edited / closed the product
);

-- Add size column if missing (for existing deployments)
alter table public.products add column if not exists size text;

-- Older databases used 'active' as the default.
alter table public.products alter column status set default 'in-stock';

-- Close-out attribution (who closed it and when), for History + undo.
alter table public.products add column if not exists closed_at timestamptz;
alter table public.products add column if not exists closed_by text;

create index if not exists products_expiry_idx on public.products (expiry_date);
create index if not exists products_status_idx on public.products (status);
create index if not exists products_closed_idx on public.products (closed_at desc);

-- Audit trail: one row per add / edit / close-out / undo.
create table if not exists public.product_events (
  id uuid primary key default gen_random_uuid(),
  product_id uuid references public.products on delete set null,
  product_name text,
  action text not null,          -- created | updated | sold | trashed | stock-out | reopened
  from_status text,
  to_status text,
  actor_id uuid,
  actor_email text,
  created_at timestamptz default now()
);

create index if not exists product_events_created_idx on public.product_events (created_at desc);
create index if not exists product_events_product_idx on public.product_events (product_id);

alter table public.product_events enable row level security;

alter table public.products enable row level security;
alter table public.profiles enable row level security;

drop policy if exists "Logged-in users can read products" on public.products;
create policy "Logged-in users can read products"
  on public.products for select to authenticated using (true);

drop policy if exists "Logged-in users can insert products" on public.products;
create policy "Logged-in users can insert products"
  on public.products for insert to authenticated with check (auth.uid() = created_by);

-- Managers read the whole trail; staff read their own actions.
create or replace function public.is_manager()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles where id = auth.uid() and role = 'Manager'
  )
$$;

revoke all on function public.is_manager() from anon;
grant execute on function public.is_manager() to authenticated;

drop policy if exists "Logged-in users can update products" on public.products;
drop policy if exists "Managers can update products" on public.products;
create policy "Managers can update products"
  on public.products for update to authenticated
  using (public.is_manager())
  with check (public.is_manager());

drop policy if exists "Staff can close or reopen products" on public.products;
create policy "Staff can close or reopen products"
  on public.products for update to authenticated
  using (not public.is_manager())
  with check (not public.is_manager());

-- Staff can change status and attribution only; managers retain full product editing.
create or replace function public.enforce_product_update_permissions()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if auth.role() is null or auth.role() = 'service_role' then
    return new;
  end if;

  if auth.role() <> 'authenticated' then
    raise exception 'Only authenticated users can update products' using errcode = '42501';
  end if;

  if public.is_manager() then
    return new;
  end if;

  if row(new.name, new.size, new.barcode, new.quantity, new.expiry_date, new.created_by)
    is distinct from
     row(old.name, old.size, old.barcode, old.quantity, old.expiry_date, old.created_by) then
    raise exception 'Only managers can edit product details' using errcode = '42501';
  end if;

  if not (
    (old.status in ('in-stock', 'active') and new.status in ('sold', 'trashed', 'stock-out'))
    or (old.status in ('sold', 'trashed', 'stock-out') and new.status = 'in-stock')
  ) then
    raise exception 'Staff can only close or reopen products' using errcode = '42501';
  end if;

  new.updated_by := auth.jwt() ->> 'email';
  if new.status = 'in-stock' then
    new.closed_by := null;
    new.closed_at := null;
  else
    new.closed_by := auth.jwt() ->> 'email';
    new.closed_at := now();
  end if;

  return new;
end;
$$;

drop trigger if exists enforce_product_update_permissions on public.products;
create trigger enforce_product_update_permissions
  before update on public.products
  for each row execute function public.enforce_product_update_permissions();

drop policy if exists "Logged-in users can read events" on public.product_events;
drop policy if exists "Read events: own or manager" on public.product_events;
create policy "Read events: own or manager"
  on public.product_events for select to authenticated
  using (actor_id = auth.uid() or public.is_manager());

drop policy if exists "Logged-in users can write own events" on public.product_events;
create policy "Logged-in users can write own events"
  on public.product_events for insert to authenticated with check (auth.uid() = actor_id);

drop policy if exists "Users read own profile" on public.profiles;
create policy "Users read own profile"
  on public.profiles for select to authenticated using (auth.uid() = id);

drop policy if exists "Users insert own profile" on public.profiles;
create policy "Users insert own profile"
  on public.profiles for insert to authenticated
  with check (auth.uid() = id and role = 'Staff');

drop policy if exists "Users update own profile" on public.profiles;
create policy "Users update own profile"
  on public.profiles for update to authenticated using (auth.uid() = id);

-- Role changes are reserved for service-role or privileged database operations.
create or replace function public.prevent_authenticated_role_escalation()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if auth.role() is not null and auth.role() <> 'service_role' then
    if tg_op = 'INSERT' and new.role is distinct from 'Staff' then
      raise exception 'Only administrators can assign profile roles' using errcode = '42501';
    end if;
    if tg_op = 'UPDATE' and new.role is distinct from old.role then
      raise exception 'Only administrators can change profile roles' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists prevent_authenticated_role_escalation on public.profiles;
create trigger prevent_authenticated_role_escalation
  before insert or update of role on public.profiles
  for each row execute function public.prevent_authenticated_role_escalation();

-- First manager bootstrap: after creating the first auth user, add their row.
--   insert into public.profiles (id, full_name, role)
--   values ('<auth-user-id>', 'Store Manager', 'Manager');

-- Migrate legacy statuses once (safe to re-run).
update public.products set status = 'in-stock' where status is null or status = 'active';
