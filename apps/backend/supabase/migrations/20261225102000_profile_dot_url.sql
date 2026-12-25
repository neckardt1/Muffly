-- Uses the same owner-only policy as the rest of the account profile.
alter table public.account_profiles add column dot_url text check (
  length(dot_url) <= 512 and dot_url ~ '^https://chatgpt[.]com/dots[?]id=[A-Za-z0-9_-]+(~[A-Za-z0-9_-]+)?$'
);
