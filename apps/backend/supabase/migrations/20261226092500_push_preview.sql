-- Only the publisher chooses the lock-screen text. Both null keeps the
-- original generic alert, including for notices scheduled before this release.
alter table muffly_private.notifications
  add column push_title text check (length(trim(push_title))>0 and length(push_title)<=120),
  add column push_body text check (length(trim(push_body))>0 and length(push_body)<=1000);
