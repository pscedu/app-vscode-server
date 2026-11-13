#!/bin/bash
# app-vscode-server - code-server (VS Code in the browser) behind the token
# gate, like every interactive app:
#
#   $OSP_APP_BIND:$OSP_APP_PORT     nginx gate     <- the session's only TCP listener
#   $OSP_APP_SOCK_DIR/app.sock      code-server, on a Unix socket
#
# The gate checks the session token and is the authentication; code-server's
# own login is off and code-server never sees OSP_APP_TOKEN. Two processes, so
# the entrypoint stays and supervises them (web/supervise.sh): bash, not sh.
set -eu
umask 077

# Bulk scratch directory. The scheduler usually hands us a TMPDIR pointing at a
# host path like /scratch/$USER/job.12345 -- and Apptainer does not necessarily
# bind it. Inside the container that path may not exist and the root
# filesystem is read-only, so `mkdir -p "$TMPDIR"` would die with "Read-only
# file system". Try the candidates in order and use the first one we can
# actually write to. Under the OSP run profile the app definition sets
# TMPDIR=<job directory>/tmp, which is bound and writable. Never bind a
# scratch parent (/scratch, a Lustre root) to make an inherited TMPDIR work:
# it shows every other job directory of the account to this container.
#
# Only bulk data goes here. Secrets, sockets and session state go in
# $OSP_APP_SOCK_DIR (created by session-env.sh under the private /tmp).
_pick_tmpdir() {
    for _d in "${TMPDIR:-}" /tmp "${HOME:-}"; do
        [ -n "$_d" ] || continue
        mkdir -p "$_d" 2>/dev/null || continue
        [ -w "$_d" ] || continue
        printf '%s' "$_d"
        return 0
    done
    return 1
}
_tmpdir_was="${TMPDIR:-}"
TMPDIR="$(_pick_tmpdir)" || {
    echo "[app] no writable scratch directory (tried TMPDIR, /tmp, HOME)" >&2
    exit 1
}
export TMPDIR
if [ -n "$_tmpdir_was" ] && [ "$_tmpdir_was" != "$TMPDIR" ]; then
    echo "[app] TMPDIR=$_tmpdir_was is not writable in this container; using $TMPDIR" >&2
fi

. /app/web/session-env.sh       # OSP_APP_PORT, OSP_APP_BIND, OSP_APP_TOKEN*, OSP_APP_SOCK_DIR; HOME, XDG_CACHE_HOME
. /app/web/supervise.sh         # installs the cleanup trap before anything starts

APP_SOCK="$OSP_APP_SOCK_DIR/app.sock"
# What the gate's /healthz asks code-server for: /healthz answers 200 once the
# server is up and needs no login.
export OSP_APP_HEALTH_PATH="${OSP_APP_HEALTH_PATH:-healthz}"

# code-server's own state lives in the session directory: its config file,
# settings, the extension host's sockets and IPC, logs. (Its defaults are under
# $HOME/.config, which a job may make read-only or unset.) It is a fresh 0700 directory under
# the private /tmp, so it is private to this session and not on the shared
# storage $TMPDIR points at. Small things only: /tmp is a ~64 MB tmpfs under
# the run profile. code-server has no read-only second extensions directory, and
# the image's is read-only, so the baked-in extensions are symlinked into the
# session's writable one rather than copied.
CS_BASE="$OSP_APP_SOCK_DIR/code-server"
mkdir -p "$CS_BASE/user-data" "$CS_BASE/extensions"
for _x in "${OSP_EXT_DIR:-/opt/code-server-ext}"/*; do
    [ -e "$_x" ] && ln -s "$_x" "$CS_BASE/extensions/${_x##*/}"
done

# Library caches and pip's user site may grow, so they go under $TMPDIR, per
# session, beside the XDG_CACHE_HOME that session-env.sh set up -- but only
# while the image's /tmp default is still in effect; a value the job set
# itself is kept. `pip install` into the read-only image falls back to the user
# site, PYTHONUSERBASE, so installs work for the session and are gone after it.
_bulk="$TMPDIR/${OSP_APP_SOCK_DIR##*/}"
if [ "${MPLCONFIGDIR:-}" = /tmp/matplotlib ]; then
    export MPLCONFIGDIR="$_bulk/matplotlib"
fi
export PYTHONUSERBASE="${PYTHONUSERBASE:-$_bulk/pyuser}"
mkdir -p "$PYTHONUSERBASE"

# The terminal's shell, and the editor's workspace: the caller's working
# directory, where their files simply are.
export SHELL=/bin/bash

# code-server on the session's Unix socket (0600, in the 0700 session
# directory), never on TCP. It is the session leader: a clean exit is a normal
# log-out and ends the session with status 0. It runs without OSP_APP_TOKEN in
# its environment, so neither it nor its terminals and the scripts run there
# carry the session's secret; only the gate does.
#
# The third argument is what /proc/<pid>/comm reports once env has handed over:
# code-server is a Node program whose main thread names itself `MainThread`.
osp_spawn leader code-server MainThread -- env -u OSP_APP_TOKEN \
    code-server \
    --socket "$APP_SOCK" \
    --socket-mode 600 \
    --auth none \
    --disable-telemetry \
    --disable-update-check \
    --config "$CS_BASE/config.yaml" \
    --user-data-dir "$CS_BASE/user-data" \
    --extensions-dir "$CS_BASE/extensions" \
    "$@" \
    "$PWD"
_cs=$OSP_PID

# Do not start the gate until code-server is listening, or the first request
# gets a 502. Up to 30 s: a first start on a cold node can be slow.
_i=0
until [ -S "$APP_SOCK" ]; do
    osp_alive "$_cs" || { echo "[app] code-server exited during startup" >&2; exit 1; }
    _i=$((_i + 1))
    [ "$_i" -lt 300 ] || { echo "[app] code-server did not start listening" >&2; exit 1; }
    sleep 0.1
done
echo "[app] code-server on unix:$APP_SOCK"

# The gate. token-gate.sh execs nginx, so the registered pid is nginx's.
osp_spawn critical gate nginx -- /app/web/token-gate.sh

osp_supervise

# The gate is the authentication: it lets a request through only with the
# session's token (first request, in the URL) or the cookie it trades it for.
# Behind it, code-server's own login is off (--auth none): its socket is
# reachable only from inside this session.
#
# Extra arguments to the container ("$@") are passed through to code-server,
# before the workspace path.
