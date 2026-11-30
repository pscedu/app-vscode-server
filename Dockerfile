# The shared session files (web/: the session contract, the token gate, the
# supervisor) come from app-template's kit image rather than a copy kept in
# this repo: a fix to them reaches this image by bumping this line.
FROM ghcr.io/onescienceplace/app-kit:1.1.0@sha256:8be57aac17696826c15692cf256dc69681ecf7b6137021ebeef09e4776118368 AS kit

FROM python:3.14-slim

ENV DEBIAN_FRONTEND=noninteractive

# git and curl are what people expect to have inside a terminal session.
#
# nginx and gettext-base (envsubst) are the token gate's; bash is the
# entrypoint's shell (web/supervise.sh needs `wait -n`) and the terminal's
# shell. Debian has no nginx-light: its nginx package is the small build.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git \
        nginx gettext-base bash \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# --- Python packages -------------------------------------------------------
# A baseline for scripts people run in the terminal. No ipykernel: it pulls in
# debugpy (see below), and nothing here is a notebook.
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# No debugpy, so no Python debugger. debugpy listens on a TCP port on the
# node's loopback while a debug session runs, and loopback is shared between
# sessions under Apptainer: any process on the node could attach to the
# debugged script without a token. Same reasoning as app-jupyter.
RUN pip uninstall -y debugpy 2>/dev/null; \
    ! python -c "import debugpy" 2>/dev/null \
    || { echo "debugpy is back" >&2; exit 1; }

# --- code-server -----------------------------------------------------------
# Upstream's standalone release: it carries its own Node, so no npm, and it
# unpacks under /opt with no root at run time. Pinned by version and verified
# by sha256 (from the release's asset digests). Bump both together.
ARG CODE_SERVER_VERSION=4.145.2
ARG CODE_SERVER_SHA256_AMD64=2f6db6c3e8b733dd6b3aeee83532e148b2bae2e392353ba85452d03572348962
ARG CODE_SERVER_SHA256_ARM64=e867a34416e2da4a83496b09580001893e7a4e5bb58a0624c4fcd22819e7d53d
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
        amd64) arch=amd64; sha="$CODE_SERVER_SHA256_AMD64" ;; \
        arm64) arch=arm64; sha="$CODE_SERVER_SHA256_ARM64" ;; \
        *) echo "unsupported architecture" >&2; exit 1 ;; \
    esac; \
    f="code-server-${CODE_SERVER_VERSION}-linux-${arch}.tar.gz"; \
    curl -fsSL -o "/tmp/$f" \
        "https://github.com/coder/code-server/releases/download/v${CODE_SERVER_VERSION}/$f"; \
    echo "$sha  /tmp/$f" | sha256sum -c -; \
    mkdir -p /opt/code-server; \
    tar -xzf "/tmp/$f" -C /opt/code-server --strip-components=1; \
    rm "/tmp/$f"; \
    ln -s /opt/code-server/bin/code-server /usr/local/bin/code-server

# --- extensions ------------------------------------------------------------
# Baked in at build time: compute nodes may be offline, so the marketplace
# (Open VSX) cannot be relied on at run time. They live in a read-only
# directory; entrypoint.sh symlinks them into the writable per-session
# --extensions-dir.
#
# ms-python.python depends on ms-python.debugpy, whose debug adapter is the
# TCP-on-loopback listener ruled out above, so that extension is removed
# again and the build fails if it comes back.
ENV OSP_EXT_DIR=/opt/code-server-ext
RUN code-server --disable-telemetry --extensions-dir "$OSP_EXT_DIR" \
        --install-extension ms-python.python \
    && rm -rf "$OSP_EXT_DIR"/ms-python.debugpy-* \
    && ! ls "$OSP_EXT_DIR" | grep -qi debugpy \
    && ls "$OSP_EXT_DIR"

# A .sif is read-only and Apptainer runs as the invoking user, so every path
# code-server and its libraries write to has to be somewhere writable. These
# are the image's fallbacks, in /tmp.
ENV HOME=/tmp \
    XDG_CACHE_HOME=/tmp/.cache \
    MPLCONFIGDIR=/tmp/matplotlib

# code-server listens on a Unix socket in the session directory; the nginx
# gate owns OSP_APP_PORT and checks the session token. OSP_APP_TOKEN_NAME is
# deliberately NOT an ENV here (BuildKit warns on the word TOKEN);
# web/session-env.sh defaults it to `token`. The gate binds $OSP_APP_BIND,
# 127.0.0.1 by default; a local `docker run -p` needs -e OSP_APP_BIND=0.0.0.0.
ENV OSP_APP_PORT=8080
EXPOSE 8080

# /etc/passwd group-writable so web/session-env.sh can add an entry for the
# runtime uid when run as `--user "$(id -u):0"`. Harmless otherwise, and
# read-only under Apptainer, which supplies the entry itself. Safe only
# because the image has no setuid programs (last step below).
RUN chmod g=u /etc/passwd /etc/group

COPY --from=kit /app/web/ /app/web/
RUN /app/web/check-deps.sh
COPY entrypoint.sh /app/entrypoint.sh
# Explicit modes. COPY preserves the build context's permissions, so a checkout
# made under a restrictive umask yields 0600/0700 files that the runtime user --
# `docker run --user`, or any user at all under Apptainer -- cannot even read.
# (The kit's files arrive with their modes set.)
RUN chmod -R a+rX /app /opt/code-server /opt/code-server-ext \
    && chmod 0755 /app/entrypoint.sh

# No setuid or setgid programs (see the /etc/passwd note above). Keep this
# after the last package install.
RUN find / -xdev -perm /6000 -type f -exec chmod a-s {} + || true

# The workspace is the caller's working directory: Docker gets it from
# WORKDIR, Apptainer from wherever the user ran the command.
# /data is a mount point. Make it writable by whoever runs the container, so a
# run without a bind mount still works for a non-root user.
RUN mkdir -p /data && chmod 1777 /data

WORKDIR /data

# Run as non-root by default. As root, nginx's workers drop to an unprivileged
# user and cannot connect to code-server's 0600 Unix socket (EACCES), so the
# gate's /healthz stays 503 and the launcher never leaves "Connecting to app
# session". A non-root uid keeps nginx's workers on the same uid as the socket
# owner. Any `--user` / Apptainer uid still overrides this.
USER 1000:0

ENTRYPOINT ["/app/entrypoint.sh"]
