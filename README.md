# app-vscode-server

[code-server](https://github.com/coder/code-server) (VS Code in the browser) as
an interactive `app-*` container, behind the token gate like every interactive
app: the gate is the session's one TCP listener and checks its token;
code-server listens on a Unix socket in the session's private directory.

```
browser ──https──▶ Satellite proxy ──ssh tunnel──▶ $OSP_APP_BIND:$OSP_APP_PORT   nginx gate
                                                    (127.0.0.1 by default)       │ cookie / 403
                                                                                 ▼
                                                  $OSP_APP_SOCK_DIR/app.sock     code-server
```

Users edit files in the working directory, use the integrated terminal, and
run Python scripts. Built the same way as `app-jupyter`; it does not use the
`linuxserver/code-server` image, which starts as root under s6-overlay,
listens on TCP 8443 with its own password, and writes to `/config`: none of
that fits the session contract.

## Run it

The token is never put on a command line: `ps` shows command lines to every
user on a node. Pass it through the environment.

```bash
export OSP_APP_TOKEN=$(openssl rand -hex 32)

# Docker (local). -e OSP_APP_TOKEN with no "=value" copies it from your
# environment. OSP_APP_BIND=0.0.0.0 because `-p` cannot reach a container's
# loopback; the host side is still published on 127.0.0.1 only.
docker run --rm --user "$(id -u):$(id -g)" \
  -p 127.0.0.1:8080:8080 -v "$PWD:/data" \
  -e OSP_APP_BIND=0.0.0.0 -e OSP_APP_TOKEN \
  ghcr.io/onescienceplace/app-vscode-server:latest

# Apptainer, under the OSP interactive run profile.
apptainer pull oras://ghcr.io/onescienceplace/app-vscode-server-sif:latest   # production pins <version>@sha256:<digest>
mkdir -p tmp
export APPTAINERENV_OSP_APP_TOKEN="$OSP_APP_TOKEN"
apptainer run \
  --contain --pid --ipc --cleanenv --no-mount bind-paths,cwd \
  --pwd "$PWD" --bind "$PWD:$PWD" \
  --env OSP_APP_PORT=8080 --env TMPDIR="$PWD/tmp" \
  app-vscode-server-sif_latest.sif
```

Then open `http://127.0.0.1:8080/?token=<the token>` (add an
`ssh -L 8080:127.0.0.1:8080 <host>` forward first if it runs elsewhere).
Through the portal the link is
`https://<session-label>.<sat-id>.sat.<domain>/?token=<token>`, handed out by
the launcher once the gate's `/healthz` answers (it asks code-server for
`/healthz`).

| Variable | Default | Meaning |
|---|---|---|
| `OSP_APP_PORT` | `8080` | the one TCP port, served by the gate |
| `OSP_APP_BIND` | `127.0.0.1` | the address it binds; `0.0.0.0` only inside a Docker job's own network, or for local `docker run -p` |
| `OSP_APP_TOKEN` | generated | per-session secret, checked by the gate |
| `OSP_APP_TOKEN_NAME` | `token` | the query parameter (and cookie) it arrives in |

## Why it is built this way

- **The gate is the authentication.** code-server runs with `--auth none` on
  `$OSP_APP_SOCK_DIR/app.sock` (`0600`, in the session's `0700` directory),
  reachable only from inside the session.
- **The token stays with the gate.** code-server is started without
  `OSP_APP_TOKEN` in its environment, so neither it nor the terminals and
  scripts run in it hold the session's secret.
- **code-server is the session leader** under `web/supervise.sh`: it exiting
  cleanly is a normal log-out (status 0); it or the gate dying ends the session
  with status 1. Its process reports itself as `MainThread`, which is the name
  the supervisor's launch check expects.

## Python and extensions

- **Python:** `python:3.14-slim` with `numpy`, `pandas` and `matplotlib`
  (`requirements.txt`). `pip install` works from the terminal: the image is
  read-only, so pip falls back to a user install under `$TMPDIR`
  (`PYTHONUSERBASE`). Installs last for the session only.
- **Extensions:** baked in at build time, because compute nodes may be offline
  and the marketplace (Open VSX) cannot be relied on at run time. The image has
  `ms-python.python`; the entrypoint symlinks it into the session's writable
  extensions directory. Add more with `--install-extension` in the `Dockerfile`.
- **No debugger.** The image has no `debugpy`, and the `ms-python.debugpy`
  extension is removed (the build fails if either is back). While a debug
  session runs, debugpy listens on a TCP port on the node's loopback, and under
  Apptainer loopback is shared between sessions, so any process on the node
  could attach to the script without a token. **Run** and the terminal work;
  the VS Code debugger does not.

## Session directory and scratch paths

code-server's user data, extensions directory and logs live in
`$OSP_APP_SOCK_DIR/code-server/…` (a fresh `0700` directory under the private
`/tmp`). `/tmp` is a small tmpfs under the run profile, so anything that can
grow (matplotlib config, the pip user site, caches) goes under `$TMPDIR`, in a
per-session directory. The entrypoint does not trust an inherited `$TMPDIR`: a
scheduler's `/scratch/$USER/job.N` is a host path Apptainer may not bind, so it
probes `$TMPDIR`, `/tmp`, `$HOME` in turn and reports on stderr which it took.
Do not bind a scratch parent (`--bind /scratch`) to make it work.

## Files

The workspace is the caller's working directory: `-v "$PWD:/data"` under Docker,
and the job directory under Apptainer. Nothing is stored in the image, and
nothing a user saves outside the working directory survives the session. That
includes editor settings and anything installed with `pip`.

## Build and test locally

```bash
docker build -t app-vscode-server:dev .      # --platform linux/amd64 on Apple Silicon
export OSP_APP_TOKEN=$(openssl rand -hex 32)
docker run --rm --user "$(id -u):$(id -g)" \
  -p 127.0.0.1:8080:8080 -v "$PWD:/data" \
  -e OSP_APP_BIND=0.0.0.0 -e OSP_APP_TOKEN app-vscode-server:dev

docker save app-vscode-server:dev -o avs.tar
apptainer build avs.sif docker-archive://avs.tar
```

Open `http://127.0.0.1:8080/?token=<the token>`. `--read-only --tmpfs
/tmp:size=64m` on `docker run` approximates the run profile and is worth
testing: read-only-filesystem and small-`/tmp` bugs never show up otherwise.
Test the `.sif` too.

`--user` is for the same reason as in `app-jupyter`: without it, files written
to the bind mount are owned by root. The uid then has no `/etc/passwd` entry, so
`whoami` fails inside the container; nothing else breaks, and Apptainer supplies
the entry itself. Run with `--user "$(id -u):0"` to let the entrypoint add one.

## Bumping versions

`CODE_SERVER_VERSION` and both `CODE_SERVER_SHA256_*` build args in the
`Dockerfile` change together (the digests are in the GitHub release's asset
list). The kit image is bumped on the first line.
