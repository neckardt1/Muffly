-- Existing and in-flight JPEGs keep their exact paths. Only a worker that
-- understands HEIC opts in, under its claim lock, before the first upload.
alter table photos.jobs add column heic boolean not null default false,
  add column accepts_heic boolean not null default false;
alter table photos.batches add column accepts_heic boolean not null default false;

-- Freeze support on first insert. Existing rows, omitted/unknown headers and
-- old clients stay on JPEG. A retry cannot upgrade a partially imported card.
alter table photos.jobs alter column accepts_heic set default
  coalesce((nullif(current_setting('request.headers',true),'')::jsonb->>'x-muffly-photo-result')='heic',false);
alter table photos.batches alter column accepts_heic set default
  coalesce((nullif(current_setting('request.headers',true),'')::jsonb->>'x-muffly-photo-result')='heic',false);

create or replace function photos.export_path(j photos.jobs, kind text) returns text
language sql immutable set search_path='' as $$
  select photos.prefix(j)||kind||case when j.edition=0 then '' else '-'||j.edition::text end||
         case when kind='result' and j.heic then '.heic' else '.jpg' end
$$;
