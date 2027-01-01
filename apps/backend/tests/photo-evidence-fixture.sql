-- Synthetic auth and storage for throwaway database tests.
create role authenticated; create role anon; create role service_role; create role supabase_auth_admin;
create schema auth;
create table auth.oauth_authorizations(id uuid primary key);
create table auth.users(id uuid primary key, is_anonymous boolean not null default false);
create table auth.sessions(id uuid primary key,user_id uuid,oauth_client_id uuid,not_after timestamptz);
create function auth.uid() returns uuid language sql stable as $$
  select (current_setting('request.jwt.claims', true)::jsonb->>'sub')::uuid
$$;
create schema storage;
create table storage.buckets(id text primary key,name text,public boolean,file_size_limit bigint);
create table storage.objects(bucket_id text,name text,created_at timestamptz default now(),metadata jsonb,unique(bucket_id,name));
alter table storage.objects enable row level security;
grant usage on schema auth,storage to authenticated;
grant select,insert on storage.objects to authenticated;
