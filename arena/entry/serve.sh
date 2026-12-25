#!/bin/sh
# Starts the server of the image. DATABASE_URL is there only when a test reads a database: without it the app opens
# without one.
set -eu
[ -n "${DATABASE_URL:-}" ] || set -- --no-database
[ -z "${DATABASE_MAX_CONN:-}" ] || export DATABASE_CONNECTIONS="$DATABASE_MAX_CONN"
exec /server serve 8080 8082 --address 0.0.0.0 \
	--https 8081 --https 8443 --certificate /certs/server.crt --key /certs/server.key \
	--data /data --compress --quiet "$@"
