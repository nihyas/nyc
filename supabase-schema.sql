-- Robin backend schema for Supabase project daclmaagxmohsocgoiad
-- Run in: Supabase Dashboard -> SQL Editor -> New query -> paste -> Run

-- 1) Tables -----------------------------------------------------------------

create table if not exists public.robin_oauth (
  user_id           uuid primary key references auth.users(id) on delete cascade,
  access_token      text,
  refresh_token     text,
  id_token          text,
  chatgpt_account_id text,
  provider          text default 'chatgpt',
  expires_at        timestamptz,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now()
);

create table if not exists public.robin_settings (
  id                  bigint generated always as identity primary key,
  user_id             uuid references auth.users(id) on delete cascade,
  telegram_bot_token  text,
  telegram_chat_id    text,
  telegram_enabled    boolean default false,
  settings            jsonb default '{}'::jsonb,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

create table if not exists public.robin_tiers (
  id         bigint generated always as identity primary key,
  user_id    uuid references auth.users(id) on delete cascade,
  tier       text not null default 'free',
  created_at timestamptz not null default now()
);

create unique index if not exists robin_tiers_user_id_key on public.robin_tiers (user_id);

create table if not exists public.robin_version (
  id         int primary key default 1 check (id = 1),
  version    text not null default '1.0.0',
  update_url text,
  updated_at timestamptz not null default now()
);

insert into public.robin_version (id, version, update_url)
values (1, '1.0.0', null)
on conflict (id) do nothing;

-- Tier provisioning trigger ---------------------------------------------------
-- Creates the robin_tiers row at signup time. Runs as the function owner
-- (SECURITY DEFINER) because auth.users is not writable by the anon role.
-- This replaces the insert that used to live inside robin_login, which lets
-- robin_login itself run as SECURITY INVOKER.

create or replace function public.robin_provision_tier()
returns trigger
language plpgsql
security definer
set search_path = public, auth
as $$
begin
  insert into public.robin_tiers (user_id, tier)
  values (new.id, 'free')
  on conflict do nothing;
  return new;
end;
$$;

drop trigger if exists robin_tiers_on_signup on auth.users;
create trigger robin_tiers_on_signup
  after insert on auth.users
  for each row execute function public.robin_provision_tier();

-- Backfill tiers for users that already exist (created before this trigger)
insert into public.robin_tiers (user_id, tier)
select id, 'free' from auth.users
on conflict do nothing;

-- 2) Login RPC ----------------------------------------------------------------
-- Robin.exe calls POST /rest/v1/rpc/robin_login before trying GoTrue, and it
-- treats any HTTP 200 response as a successful login without checking "ok".
-- This function must therefore never return HTTP 200. Tier provisioning now
-- happens in the robin_tiers_on_signup trigger above, so this function only
-- raises an exception, forcing the client to fall back to
-- /auth/v1/token?grant_type=password, which verifies the username
-- (<username>@robin.local) and password against auth.users.
-- It performs no privileged work, so SECURITY INVOKER is correct here.

create or replace function public.robin_login(p_username text, p_password text)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
begin
  -- Unused: provisioning moved to the auth.users signup trigger.
  -- Force the desktop client onto the real GoTrue password grant.
  raise exception 'robin_login: authenticate via GoTrue password grant'
    using errcode = 'P0001';
end;
$$;

-- 3) Row Level Security -------------------------------------------------------

alter table public.robin_oauth     enable row level security;
alter table public.robin_settings  enable row level security;
alter table public.robin_tiers     enable row level security;

-- Users can only touch their own rows
drop policy if exists robin_oauth_own on public.robin_oauth;
create policy robin_oauth_own on public.robin_oauth
  for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists robin_settings_own on public.robin_settings;
create policy robin_settings_own on public.robin_settings
  for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

drop policy if exists robin_tiers_own on public.robin_tiers;
create policy robin_tiers_own on public.robin_tiers
  for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

-- robin_version is readable by anyone (update check)
drop policy if exists robin_version_read on public.robin_version;
create policy robin_version_read on public.robin_version
  for select using (true);

-- 4) API grants ---------------------------------------------------------------
-- RLS policies alone are not enough: PostgREST roles still need table
-- privileges. robin_version is checked before login, so anon needs SELECT.
-- Authenticated users get CRUD on their own rows; RLS limits them to user_id.

grant select on public.robin_version to anon, authenticated;

grant select, insert, update, delete
  on public.robin_oauth, public.robin_settings, public.robin_tiers
  to authenticated;

-- 5) Storage bucket -----------------------------------------------------------

insert into storage.buckets (id, name, public)
values ('robin-evidence', 'robin-evidence', false)
on conflict (id) do nothing;

-- Users can upload/read their own folder (path prefix = user_id)
drop policy if exists robin_evidence_insert on storage.objects;
create policy robin_evidence_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'robin-evidence' and (storage.foldername(name))[1] = auth.uid()::text);

drop policy if exists robin_evidence_select on storage.objects;
create policy robin_evidence_select on storage.objects
  for select to authenticated
  using (bucket_id = 'robin-evidence' and (storage.foldername(name))[1] = auth.uid()::text);
