# Morning rehearsal

The daily 8:40 a.m. Pacific user timer runs a read-only query. Set the selected
Household member’s first name in the private runner directory under `morning-member`.
The query requires a unique matching Household membership with a confirmed account.
Only ordered classes of open, visible Household tasks leave Postgres. Dates and names
are replaced before replay. Private tasks, cards and grades in the browser are fixtures.

Build the disposable runner from reviewed Git files on the rootless Docker host.
Refresh this image after changes to the web flow. The browser runs without network
access or host mounts and starts with two empty in-memory databases for Finish and Skip.

```sh
git archive HEAD package.json package-lock.json apps ops/morning | docker build -t muffly-morning:local -f ops/morning/Dockerfile -
install -m 0644 ops/morning/muffly-morning.{service,timer} ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user start muffly-morning.service
systemctl --user enable --now muffly-morning.timer
```

Inspect the private `~/db-release-state/morning/latest.html` for the seven frames.
A failed step runs again in a clean container. A second failure marks the service
failed and writes the failing steps to `issue.txt`. A successful run clears the issue.
To run with entirely synthetic inputs, pipe `["focus","today","quiet","other"]`
to `docker run --rm -i --network=none muffly-morning:local`, then pipe its output
to `python3 ops/morning/run.py --render` for the HTML replay.
