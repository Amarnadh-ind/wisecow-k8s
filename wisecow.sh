#!/usr/bin/env bash
#
# Wisecow - a tiny "cow wisdom" web server.
# Upstream: https://github.com/nyrahul/wisecow
#
# Behaviour is unchanged from upstream. Four small changes make it safe to run
# in a hardened container (see "App changes" in README.md):
#   1. Port is configurable through SRVPORT (default 4499).
#   2. The response FIFO lives in a private temp dir, so the root filesystem
#      can be mounted read-only.
#   3. Responses carry a valid HTTP status line and headers (CRLF terminated).
#   4. SIGTERM/SIGINT exit cleanly and remove the FIFO.

set -uo pipefail

SRVPORT="${SRVPORT:-4499}"
RSPDIR="$(mktemp -d "${TMPDIR:-/tmp}/wisecow.XXXXXX")"
RSPFILE="${RSPDIR}/response"

cleanup() { rm -rf "$RSPDIR"; }
trap cleanup EXIT
trap 'exit 0' TERM INT

get_api() {
	read -r line || true
	# Request line goes to stdout, i.e. the container log.
	echo "$(date -u +%FT%TZ) ${line%$'\r'}"
}

handleRequest() {
	# 1) Process the request
	get_api
	mod="$(fortune)"

	# 2) Write the response into the FIFO; nc sends it back to the client.
	{
		printf 'HTTP/1.1 200 OK\r\n'
		printf 'Content-Type: text/html; charset=utf-8\r\n'
		printf 'Connection: close\r\n'
		printf '\r\n'
		printf '<pre>%s</pre>\n' "$(cowsay "$mod")"
	} >"$RSPFILE"
}

prerequisites() {
	local bin
	for bin in cowsay fortune nc; do
		if ! command -v "$bin" >/dev/null 2>&1; then
			echo "Install prerequisites: cowsay, fortune, netcat-openbsd (missing: $bin)." >&2
			exit 1
		fi
	done
}

main() {
	prerequisites
	mkfifo "$RSPFILE"
	echo "Wisdom served on port=$SRVPORT..."

	while true; do
		# `cat` is deliberate (not `nc < FIFO`): opening a FIFO for reading
		# blocks until a writer appears, so a redirect would stop nc from ever
		# listening. cat blocks instead, while nc accepts the connection.
		# shellcheck disable=SC2002
		cat "$RSPFILE" | nc -lN "$SRVPORT" | handleRequest
		sleep 0.01
	done
}

main
