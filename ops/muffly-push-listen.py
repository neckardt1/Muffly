"""Wake the provider over a private pipe. Never forward a PostgreSQL payload."""
import select
import sys

import psycopg2


db = psycopg2.connect("", application_name="muffly-push-listener", connect_timeout=10,
                       keepalives_idle=60, keepalives_interval=10, keepalives_count=3)
db.autocommit = True
with db.cursor() as cursor:
    cursor.execute("LISTEN muffly_push_due")

# Recheck the queue after LISTEN commits, including on reconnect.
print("+", flush=True)
while True:
    ready, _, _ = select.select([db, sys.stdin], [], [])
    if sys.stdin in ready:  # Parent exited.
        break
    db.poll()
    if db.notifies:
        db.notifies.clear()
        print("+", flush=True)
