-- Review only. A release must provision and verify pg_cron independently
-- of the photo worker. Missing scheduler support must fail the release check.
select cron.schedule('muffly-purge-photo-evidence','* * * * *','select photos.expire_evidence()');
