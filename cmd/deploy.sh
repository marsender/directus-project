#!/bin/bash
#
# Production deploy, run by hand on the server as the user who runs pm2 (not root):
#   cmd/deploy.sh
#
# Directus is down from the "Stop" step to the end. Stops at the first failing step.
#
# Everything runs inside main(), called on the last line: bash has then read the whole file
# before `git pull` rewrites it.

set -euo pipefail

app=directus-project
port=8055
started=0
stopped=0

main() {
	local repo dump
	repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

	if [ "$(id -u)" -eq 0 ]; then
		echo "STOP: run as the user who runs pm2, not root, nothing done" >&2
		return 1
	fi
	cd "$repo"
	if [ ! -f .env_db_password ]; then
		echo "STOP: no .env_db_password in $repo, nothing done" >&2
		return 1
	fi
	if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
		echo "STOP: local changes in the repo, nothing done" >&2
		return 1
	fi
	if ! pm2 describe "$app" >/dev/null 2>&1; then
		echo "STOP: pm2 has no $app process, nothing done" >&2
		return 1
	fi
	started=1

	step "Update code"
	git checkout main
	git pull --ff-only

	step "Stop"
	stopped=1
	pm2 stop "$app"

	step "Back up the database"
	cmd/backup_db.sh
	# A dated copy: a rerun after a failed migration overwrites the dump with the half-migrated database
	dump=cmd/$(cat .env_db_database)
	cp "$dump.sql" "$dump-$(date +%Y%m%d-%H%M%S).sql"

	step "Install dependencies"
	# npm ci installs the committed lockfile as is, where npm install would rewrite it
	npm ci --no-fund --no-audit --no-update-notifier

	step "Migrate the database"
	npx --no-install directus database migrate:latest

	step "Start"
	pm2 restart "$app"
	stopped=0

	step "Check"
	wait_for 200 "http://127.0.0.1:$port/server/health"
	check 200 "http://127.0.0.1:$port/admin/login"

	echo
	echo "DEPLOY OK"
}

step() {
	echo
	echo "==> $1"
}

http_code() {
	curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$1" || true
}

# The server needs a few seconds to listen after the restart
wait_for() {
	local expected=$1 url=$2 code
	for _ in $(seq 1 60); do
		code=$(http_code "$url")
		if [ "$code" = "$expected" ]; then
			echo "$code $url"
			return 0
		fi
		sleep 1
	done
	echo "$url answers $code, expected $expected" >&2
	return 1
}

check() {
	local expected=$1 url=$2 code
	code=$(http_code "$url")
	if [ "$code" != "$expected" ]; then
		echo "$url answers $code, expected $expected" >&2
		return 1
	fi
	echo "$code $url"
}

# shellcheck disable=SC2329 # invoked by the EXIT trap
on_exit() {
	local rc=$?
	if [ "$rc" -ne 0 ] && [ "$started" -eq 1 ]; then
		echo "DEPLOY FAILED (exit $rc): see the first error above" >&2
		if [ "$stopped" -eq 1 ]; then
			echo "$app is STOPPED: fix the error, then run cmd/deploy.sh again" >&2
		fi
	fi
}

trap on_exit EXIT

main "$@"
exit
