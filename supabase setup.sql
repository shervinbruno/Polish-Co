-- =====================================================================
-- Polish & Co. Supply Manager — Supabase backend setup (Phase 1)
-- Run in: Supabase Dashboard -> SQL Editor -> New query -> paste -> Run.
-- Re-runnable: uses IF NOT EXISTS / CREATE OR REPLACE / guarded blocks.
-- =====================================================================

-- =====================================================================
-- 1) PROFILES  (one row per user; role + country live here)
-- =====================================================================
create table if not exists public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  email      text,
  full_name  text,
  role       text not null default 'seller' check (role in ('seller','power','admin')),
  countries  text[] not null default '{}' check (countries <@ array['Antigua','Dominica']::text[]), -- sellers: 1–2 islands; power/admin: leave empty (they see both)
  created_at timestamptz default now()
);

-- Auto-create a profile when a user signs up (default: seller, no country).
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, email, full_name, role)
  values (new.id, new.email, coalesce(new.raw_user_meta_data->>'full_name',''), 'seller')
  on conflict (id) do nothing;
  return new;
end; $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users for each row execute function public.handle_new_user();

-- =====================================================================
-- 2) ROLE HELPERS  (SECURITY DEFINER avoids RLS recursion on profiles)
-- =====================================================================
create or replace function public.auth_role() returns text
  language sql stable security definer set search_path = public as
$$ select role from public.profiles where id = auth.uid() $$;

create or replace function public.auth_countries() returns text[]
  language sql stable security definer set search_path = public as
$$ select coalesce(countries, '{}') from public.profiles where id = auth.uid() $$;

create or replace function public.is_admin() returns boolean
  language sql stable security definer set search_path = public as
$$ select coalesce(public.auth_role() = 'admin', false) $$;

create or replace function public.sees_all() returns boolean   -- power + admin see both countries
  language sql stable security definer set search_path = public as
$$ select coalesce(public.auth_role() in ('power','admin'), false) $$;

create or replace function public.can_country(c text) returns boolean
  language sql stable security definer set search_path = public as
$$ select public.sees_all() or c = any(public.auth_countries()) $$;

-- Atomic per-island stock adjustments (safe under concurrent sellers).
create or replace function public.decrement_stock(p_product uuid, p_country text, p_qty int)
  returns void language sql security definer set search_path = public as
$$ update public.inventory set stock = greatest(0, stock - p_qty)
   where product_id = p_product and country = p_country and public.can_country(p_country) $$;

create or replace function public.increment_stock(p_product uuid, p_country text, p_qty int)
  returns void language sql security definer set search_path = public as
$$ update public.inventory set stock = stock + p_qty
   where product_id = p_product and country = p_country and public.can_country(p_country) $$;

-- =====================================================================
-- 3) NUMBER SEQUENCES  (sale / invoice / return running numbers)
-- =====================================================================
create sequence if not exists public.sale_no_seq   start 5001;
create sequence if not exists public.invoice_no_seq start 1001;
create sequence if not exists public.return_no_seq  start 9001;

-- =====================================================================
-- 4) CATALOGUE + STOCK
-- =====================================================================
-- Products = shared/global catalogue (one definition for both islands).
create table if not exists public.products (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  category   text,
  brand      text,
  size       text,
  tier       text default 'fast' check (tier in ('fast','steady','niche')),
  sell       numeric default 0,        -- USD list price (base)
  low        int default 5,            -- default low-stock threshold
  image_url  text default '',
  vendors    jsonb default '[]'::jsonb, -- vendor list (reference data)
  created_at timestamptz default now()
);

-- Inventory = per-country stock for each product.
create table if not exists public.inventory (
  id         uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products(id) on delete cascade,
  country    text not null check (country in ('Antigua','Dominica')),
  stock      int default 0,
  low        int,                       -- optional per-country override of products.low
  unique (product_id, country)
);

-- =====================================================================
-- 5) CLIENTS  (country-scoped salons)
-- =====================================================================
create table if not exists public.clients (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  contact    text,
  phone      text,
  email      text,
  country    text not null check (country in ('Antigua','Dominica')),
  address    text,
  lat        double precision,
  lng        double precision,
  terms      text default 'On delivery',
  created_at timestamptz default now()
);

-- =====================================================================
-- 6) SALES (POS) + line items
-- =====================================================================
create table if not exists public.sales (
  id           uuid primary key default gen_random_uuid(),
  number       int default nextval('public.sale_no_seq'),
  country      text not null check (country in ('Antigua','Dominica')),
  seller_id    uuid default auth.uid() references public.profiles(id),
  date         timestamptz default now(),
  method       text,         -- cash | card | stripe
  receipt_mode text,         -- email | print | none
  email        text,
  stripe_link  text,
  subtotal     numeric default 0,
  created_at   timestamptz default now()
);
create table if not exists public.sale_items (
  id         uuid primary key default gen_random_uuid(),
  sale_id    uuid not null references public.sales(id) on delete cascade,
  product_id uuid references public.products(id),
  name       text,
  qty        int,
  price      numeric
);

-- =====================================================================
-- 7) INVOICES + line items
-- =====================================================================
create table if not exists public.invoices (
  id            uuid primary key default gen_random_uuid(),
  number        int default nextval('public.invoice_no_seq'),
  client_id     uuid references public.clients(id),
  country       text not null check (country in ('Antigua','Dominica')),
  status        text default 'sent' check (status in ('draft','sent','paid','void')),
  terms         text default 'On delivery',
  date          timestamptz default now(),
  due_date      timestamptz,
  paid_date     timestamptz,
  tax_pct       numeric default 0,
  bill_to       text,
  note          text,
  stripe_link   text,
  stock_applied boolean default false,
  created_by    uuid default auth.uid() references public.profiles(id),
  created_at    timestamptz default now()
);
create table if not exists public.invoice_items (
  id         uuid primary key default gen_random_uuid(),
  invoice_id uuid not null references public.invoices(id) on delete cascade,
  product_id uuid references public.products(id),
  name       text,
  qty        int,
  price      numeric
);

-- =====================================================================
-- 8) RETURNS + line items
-- =====================================================================
create table if not exists public.returns (
  id          uuid primary key default gen_random_uuid(),
  number      int default nextval('public.return_no_seq'),
  sale_id     uuid references public.sales(id),
  sale_number int,
  country     text not null check (country in ('Antigua','Dominica')),
  date        timestamptz default now(),
  reason      text,
  amount      numeric default 0,
  method      text,
  created_by  uuid default auth.uid() references public.profiles(id)
);
create table if not exists public.return_items (
  id         uuid primary key default gen_random_uuid(),
  return_id  uuid not null references public.returns(id) on delete cascade,
  product_id uuid references public.products(id),
  name       text,
  qty        int,
  price      numeric
);

-- =====================================================================
-- 9) STORE PROFILES (per country) + global app settings
-- =====================================================================
create table if not exists public.stores (
  country       text primary key check (country in ('Antigua','Dominica')),
  business_name text,
  address       text,
  phone         text,
  email         text,
  currency      text default 'XCD',
  symbol        text default 'EC$',
  tax_label     text default 'ABST',
  tax_pct       numeric default 17,
  fx_from_usd   numeric default 2.70
);
create table if not exists public.app_settings (
  id                   boolean primary key default true check (id), -- singleton row
  brand                text default 'Polish & Co.',
  default_payment_link text default '',
  stripe_dashboard_url text default 'https://dashboard.stripe.com/payment-links'
);

-- =====================================================================
-- 10) ROW-LEVEL SECURITY
-- =====================================================================
alter table public.profiles      enable row level security;
alter table public.products      enable row level security;
alter table public.inventory     enable row level security;
alter table public.clients       enable row level security;
alter table public.sales         enable row level security;
alter table public.sale_items    enable row level security;
alter table public.invoices      enable row level security;
alter table public.invoice_items enable row level security;
alter table public.returns       enable row level security;
alter table public.return_items  enable row level security;
alter table public.stores        enable row level security;
alter table public.app_settings  enable row level security;

-- ---- profiles: everyone signed-in can read (to show seller names); only admin writes ----
drop policy if exists profiles_sel on public.profiles;
create policy profiles_sel on public.profiles for select using (auth.uid() is not null);
drop policy if exists profiles_admin_ins on public.profiles;
create policy profiles_admin_ins on public.profiles for insert with check (public.is_admin());
drop policy if exists profiles_admin_upd on public.profiles;
create policy profiles_admin_upd on public.profiles for update using (public.is_admin());
drop policy if exists profiles_admin_del on public.profiles;
create policy profiles_admin_del on public.profiles for delete using (public.is_admin());

-- ---- products: all read; power+admin manage ----
drop policy if exists products_sel on public.products;
create policy products_sel on public.products for select using (auth.uid() is not null);
drop policy if exists products_w on public.products;
create policy products_w on public.products for all using (public.sees_all()) with check (public.sees_all());

-- ---- inventory: country-scoped read + write ----
drop policy if exists inv_sel on public.inventory;
create policy inv_sel on public.inventory for select using (public.can_country(country));
drop policy if exists inv_w on public.inventory;
create policy inv_w on public.inventory for all using (public.can_country(country)) with check (public.can_country(country));

-- ---- clients: country-scoped ----
drop policy if exists clients_sel on public.clients;
create policy clients_sel on public.clients for select using (public.can_country(country));
drop policy if exists clients_w on public.clients;
create policy clients_w on public.clients for all using (public.can_country(country)) with check (public.can_country(country));

-- ---- sales: country-scoped read/insert; edits/deletes managers only ----
drop policy if exists sales_sel on public.sales;
create policy sales_sel on public.sales for select using (public.can_country(country));
drop policy if exists sales_ins on public.sales;
create policy sales_ins on public.sales for insert with check (public.can_country(country));
drop policy if exists sales_upd on public.sales;
create policy sales_upd on public.sales for update using (public.sees_all());
drop policy if exists sales_del on public.sales;
create policy sales_del on public.sales for delete using (public.sees_all());

-- sale_items inherit access from their parent sale
drop policy if exists si_sel on public.sale_items;
create policy si_sel on public.sale_items for select
  using (exists (select 1 from public.sales s where s.id = sale_id and public.can_country(s.country)));
drop policy if exists si_ins on public.sale_items;
create policy si_ins on public.sale_items for insert
  with check (exists (select 1 from public.sales s where s.id = sale_id and public.can_country(s.country)));
drop policy if exists si_del on public.sale_items;
create policy si_del on public.sale_items for delete using (public.sees_all());

-- ---- invoices: country-scoped create/read/update; hard delete = managers ----
drop policy if exists inv_isel on public.invoices;
create policy inv_isel on public.invoices for select using (public.can_country(country));
drop policy if exists inv_iins on public.invoices;
create policy inv_iins on public.invoices for insert with check (public.can_country(country));
drop policy if exists inv_iupd on public.invoices;
create policy inv_iupd on public.invoices for update using (public.can_country(country)) with check (public.can_country(country));
drop policy if exists inv_idel on public.invoices;
create policy inv_idel on public.invoices for delete using (public.sees_all());

drop policy if exists ii_sel on public.invoice_items;
create policy ii_sel on public.invoice_items for select
  using (exists (select 1 from public.invoices i where i.id = invoice_id and public.can_country(i.country)));
drop policy if exists ii_w on public.invoice_items;
create policy ii_w on public.invoice_items for all
  using (exists (select 1 from public.invoices i where i.id = invoice_id and public.can_country(i.country)))
  with check (exists (select 1 from public.invoices i where i.id = invoice_id and public.can_country(i.country)));

-- ---- returns: country-scoped create/read; edits/deletes managers only ----
drop policy if exists ret_sel on public.returns;
create policy ret_sel on public.returns for select using (public.can_country(country));
drop policy if exists ret_ins on public.returns;
create policy ret_ins on public.returns for insert with check (public.can_country(country));
drop policy if exists ret_del on public.returns;
create policy ret_del on public.returns for delete using (public.sees_all());

drop policy if exists ri_sel on public.return_items;
create policy ri_sel on public.return_items for select
  using (exists (select 1 from public.returns r where r.id = return_id and public.can_country(r.country)));
drop policy if exists ri_ins on public.return_items;
create policy ri_ins on public.return_items for insert
  with check (exists (select 1 from public.returns r where r.id = return_id and public.can_country(r.country)));

-- ---- stores + app_settings: all read; admin writes ----
drop policy if exists stores_sel on public.stores;
create policy stores_sel on public.stores for select using (auth.uid() is not null);
drop policy if exists stores_w on public.stores;
create policy stores_w on public.stores for all using (public.is_admin()) with check (public.is_admin());

drop policy if exists settings_sel on public.app_settings;
create policy settings_sel on public.app_settings for select using (auth.uid() is not null);
drop policy if exists settings_w on public.app_settings;
create policy settings_w on public.app_settings for all using (public.is_admin()) with check (public.is_admin());

-- =====================================================================
-- 11) REALTIME  (so the app updates live across devices)
-- =====================================================================
do $$
declare t text;
begin
  foreach t in array array['products','inventory','clients','sales','sale_items',
                           'invoices','invoice_items','returns','return_items','stores','app_settings']
  loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null; when others then null;
    end;
  end loop;
end $$;

-- =====================================================================
-- 12) SEED  (store profiles, settings, a few products with stock)
-- =====================================================================
insert into public.stores (country,business_name,address,phone,email,currency,symbol,tax_label,tax_pct,fx_from_usd) values
  ('Antigua','Polish & Co. — Antigua','St. Mary''s St, St. John''s, Antigua','+1 268-000-0000','antigua@polishco.com','XCD','EC$','ABST',17,2.70),
  ('Dominica','Polish & Co. — Dominica','Great George St, Roseau, Dominica','+1 767-000-0000','dominica@polishco.com','XCD','EC$','VAT',15,2.70)
on conflict (country) do nothing;

insert into public.app_settings (id) values (true) on conflict (id) do nothing;

-- A starter set of products; inventory seeded for BOTH islands.
do $$
declare
  pid uuid;
  rec record;
begin
  for rec in
    select * from (values
      ('Gel Polish — Color (15ml)','Gel Polish','Beetles / Canni','15 ml','fast',5.00,30,40),
      ('Top Coat (No-Wipe)','Base & Top','GelFinity / Beetles','15 ml','fast',6.00,24,30),
      ('Base Coat / Foundation','Base & Top','Beetles / GelFinity','15 ml','fast',6.00,24,28),
      ('Builder Gel / BIAB (Clear)','Builder Gel','Mia Secret / Beetles','15 ml','fast',8.00,20,25),
      ('Acrylic Liquid / EMA (32oz)','Acrylic','Kiara Sky / Makartt Pro','32 fl oz','steady',55.00,4,6),
      ('Nail Glue (Brush-on)','Nail Glue','Beetles / Super-Nail','15 ml','fast',4.50,35,45),
      ('Chrome Powder Set (Mirror)','Chrome / Effect','Saviland / Beetles','Set','niche',14.00,6,8),
      ('UV/LED Lamp (Full)','Lamps','SUNUV','48W','steady',40.00,3,4),
      ('Nitrile Gloves (100ct)','Disposables','SwiftGrip / Hand-E','100 ct','fast',10.00,24,30)
    ) as t(name,category,brand,size,tier,sell,low,seedstock)
  loop
    insert into public.products (name,category,brand,size,tier,sell,low)
    values (rec.name,rec.category,rec.brand,rec.size,rec.tier,rec.sell,rec.low)
    returning id into pid;
    insert into public.inventory (product_id,country,stock,low) values
      (pid,'Antigua',rec.seedstock,rec.low),
      (pid,'Dominica',rec.seedstock,rec.low);
  end loop;
end $$;

-- =====================================================================
-- DONE.
-- NEXT: create your users (Authentication -> Users -> Add user, or let them
-- sign up in the app), then promote yourself to admin:
--    update public.profiles set role='admin', countries='{}' where email='YOU@EMAIL.com';
-- A seller on ONE island:
--    update public.profiles set role='seller', countries=array['Dominica'] where email='SELLER@EMAIL.com';
-- A seller on BOTH islands (e.g. covering everywhere):
--    update public.profiles set role='seller', countries=array['Antigua','Dominica'] where email='SELLER@EMAIL.com';
-- A power user (reports + purchasing, both countries automatically):
--    update public.profiles set role='power', countries='{}' where email='POWER@EMAIL.com';
-- =====================================================================
