#!/bin/bash
# The only thing the deploy key of GitHub Actions can run on ovh1: the forced command of its line in ~/.ssh/authorized_keys.
# Installed as /opt/remindly/gate.sh; a change here reaches the box by hand:
#   install -m 755 deploy/gate.sh /opt/remindly/gate.sh
#
#   ssh ovh1 check           answers "ok"
#   ssh ovh1 deploy <sha>    builds that commit's image and rolls the `remindly` container
#
# A commit must already be on `main`. The deploy runs in its own session with its output in a log this follows: a
# cancelled job or a dropped connection never cuts it in the middle.
set -euo pipefail

export OPT=/opt/remindly
export SRC=$OPT/src

read -r action sha extra <<<"${SSH_ORIGINAL_COMMAND:-}"
[ -z "${extra:-}" ] || { echo "::error::remindly gate: too many words"; exit 2; }
export sha

deploy() {
	exec 9>"$OPT/.deploy.lock"
	flock -w 1500 9
	git -C "$SRC" checkout --quiet --force --detach "$sha"
	git -C "$SRC" log -1 --oneline
	test -f "$OPT/remindly.env" || { echo "::error::$OPT/remindly.env is missing"; exit 1; }
	# Only the VITE_* values: they are baked into the client bundle at build time.
	export $(grep -E '^VITE_[A-Z_]+=' "$OPT/remindly.env" | xargs)
	nice -n 12 docker build --build-arg VITE_PHOTOS_PUBLIC_URL --build-arg VITE_POSTHOG_KEY \
		-t remindly:local -t "remindly:${sha:0:7}" "$SRC"
	mkdir -p "$OPT/data"
	cp "$SRC/deploy/docker-compose.yml" "$OPT/docker-compose.yml"
	docker compose -f "$OPT/docker-compose.yml" up -d --force-recreate 9>&-
	local s=missing
	for _ in $(seq 40); do
		s=$(docker inspect -f '{{.State.Health.Status}}' remindly 2>/dev/null || echo missing)
		[ "$s" = healthy ] && break
		sleep 3
	done
	if [ "$s" != healthy ]; then
		docker logs --tail 80 remindly
		echo "::error::remindly never became healthy"
		exit 1
	fi
	echo "remindly healthy"
	# Keeps the last five builds' tags for a quick manual rollback (`docker tag remindly:<sha> remindly:local`).
	docker images remindly --format '{{.Tag}}' | { grep -v '^local$' || true; } | tail -n +6 | sed 's/^/remindly:/' | xargs -r docker rmi || true
}
export -f deploy

case "${action:-}" in
	check) echo ok ;;
	deploy)
		[[ "${sha:-}" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::remindly gate: a full commit sha is required"; exit 2; }
		git -C "$SRC" fetch --quiet --no-tags origin +refs/heads/main:refs/remotes/origin/main
		git -C "$SRC" merge-base --is-ancestor "$sha" refs/remotes/origin/main 2>/dev/null || { echo "::error::remindly gate: $sha is not on main"; exit 2; }
		mkdir -p "$OPT/logs"
		find "$OPT/logs" -name '*.log' -mtime +30 -delete
		log="$OPT/logs/$(date -u +%Y%m%dT%H%M%S)-${sha:0:7}.log"
		: >"$log"
		setsid bash -euo pipefail -c deploy >"$log" 2>&1 </dev/null &
		pid=$!
		tail -n +1 --pid="$pid" -f "$log"
		wait "$pid"
		;;
	*) echo "::error::remindly gate: unknown action"; exit 2 ;;
esac
