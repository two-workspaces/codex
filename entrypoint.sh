#!/bin/bash
set -e

# /root is a Railway volume: empty on first boot, root-owned. Seed dotfiles once
# (flag file, not per-file checks: local docker pre-copies the image's /root into a
# fresh volume, which would otherwise shadow our skel).
if [ ! -f /root/.codex-box-seeded ]; then
  cp -af /opt/skel/. /root/ && touch /root/.codex-box-seeded
fi
# Volumes seeded before .profile was in skel: login shells (SSH, tmux) never read ~/.bashrc.
[ -f /root/.profile ] || cp /opt/skel/.profile /root/
mkdir -p /root/.ssh /root/src && chmod 700 /root/.ssh

# No SSH server unless the service sets ROOT_PASSWORD or AUTHORIZED_KEYS. Railway's rules
# don't allow SSH daemons, so new deploys use the web terminal and `railway ssh`; deploys
# made before 2026-11-30 carry ROOT_PASSWORD and keep the SSH they had.
if [ -n "${ROOT_PASSWORD:-}${AUTHORIZED_KEYS:-}" ]; then
# Persist SSH host keys on the volume so clients don't see "host key changed" after redeploys.
mkdir -p /root/.ssh-host
for t in rsa ed25519; do
  [ -f "/root/.ssh-host/ssh_host_${t}_key" ] || ssh-keygen -q -t "$t" -N '' -f "/root/.ssh-host/ssh_host_${t}_key"
  cp -f "/root/.ssh-host/ssh_host_${t}_key" "/root/.ssh-host/ssh_host_${t}_key.pub" /etc/ssh/
  chmod 600 "/etc/ssh/ssh_host_${t}_key"
done

# Root login: password from ROOT_PASSWORD, optional keys from AUTHORIZED_KEYS.
[ -n "${ROOT_PASSWORD:-}" ] && echo "root:${ROOT_PASSWORD}" | chpasswd
[ -n "${AUTHORIZED_KEYS:-}" ] && printf '%s\n' "$AUTHORIZED_KEYS" > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys
cat > /etc/ssh/sshd_config.d/railway.conf <<CFG
Port 22
ListenAddress 0.0.0.0
ListenAddress ::
PermitRootLogin yes
PasswordAuthentication $([ -n "${ROOT_PASSWORD:-}" ] && echo yes || echo no)
ClientAliveInterval 60
CFG
/usr/sbin/sshd
else
echo "== SSH server off (no ROOT_PASSWORD or AUTHORIZED_KEYS): use the web terminal or \`railway ssh\`"
fi

# Make service variables visible to SSH sessions too (sshd strips the environment).
env | grep -E '^(OPENAI_|CODEX_|GH_TOKEN|GITHUB_TOKEN|TZ|PORT)' | sed 's/^/export /; s/=/="/; s/$/"/' > /etc/profile.d/railway-env.sh || true

# Small plans (Free 0.5 GB, Trial 1 GB) cap the whole service's memory. A busy
# codex session (or the Node builds it runs) grows past that and the kernel OOM-kills it, which Railway counts
# as a failed deploy. Cap Node's heap at 60% of the limit there, so V8 collects
# garbage harder instead. Services over 2 GB, or with NODE_OPTIONS set, keep the default.
mem=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || echo max)
if [ -z "${NODE_OPTIONS:-}" ] && [ "$mem" != max ] && [ "$mem" -le $((2 * 1024 * 1024 * 1024)) ] 2>/dev/null; then
  heap=$((mem * 6 / 10 / 1024 / 1024))
  echo "export NODE_OPTIONS=\"--max-old-space-size=${heap}\"" >> /etc/profile.d/railway-env.sh
  export NODE_OPTIONS="--max-old-space-size=${heap}"
  echo "== memory limit $((mem / 1024 / 1024)) MB: capping Node's heap at ${heap} MB"
fi

# nginx on $PORT: unauthenticated /healthcheck for Railway, everything else to ttyd.
cat > /etc/nginx/sites-enabled/default <<CFG
server {
  listen ${PORT} default_server;
  listen [::]:${PORT} default_server;
  location = /healthcheck { return 200 "ok"; }
  location / {
    proxy_pass http://127.0.0.1:7682;
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host \$host;
    proxy_read_timeout 1d;
  }
}
CFG
nginx

# Railway counts the kernel's cache of files this container has touched as the
# service's memory, and with no memory pressure it is never freed: one npm
# install shows as hundreds of MB. Drop it for the home volume every 15 min.
( while sleep 900; do nice -n 19 drop-file-cache /root /tmp || true; done ) &

# Codex's Linux sandbox (bubblewrap) needs user namespaces, which Railway's container
# runtime refuses ("bwrap: Creating new namespace failed: Permission denied"), so every
# sandboxed command would fail. The container is the sandbox here: give Codex full
# access inside it. Written only when there is no config yet, so edits stick.
mkdir -p /root/.codex
if [ ! -f /root/.codex/config.toml ]; then
  cat > /root/.codex/config.toml <<'TOML'
# Written by the Railway template on first boot. Codex's own sandbox cannot start in
# Railway's container (no user namespaces), so it runs unsandboxed inside the box.
sandbox_mode = "danger-full-access"
approval_policy = "on-request"

# On first start Codex copies itself (about 420 MB) into ~/.codex/packages for its
# background app-server daemon. That copy takes about 1 GB of memory while it runs, so a
# 0.5 GB service kills Codex before it opens, and it nearly fills a 0.5 GB volume. Off
# here; set it to true on a bigger service if you use the daemon (remote control).
[features]
daemon_auto_start = false
TOML
fi

# OPENAI_API_KEY set: save it as Codex's login on every boot, so a changed key takes
# effect. A ChatGPT login done inside the box (tokens in auth.json) wins and is kept.
if [ -n "${OPENAI_API_KEY:-}" ] && ! grep -q '"tokens"' /root/.codex/auth.json 2>/dev/null; then
  printenv OPENAI_API_KEY | codex login --with-api-key >/dev/null 2>&1 \
    && echo "== codex signed in with OPENAI_API_KEY" || echo "== codex login with OPENAI_API_KEY failed"
fi

echo "== codex-box ready: web terminal on :${PORT}$(pgrep -x sshd >/dev/null && echo ", sshd on :22"), $(codex --version 2>/dev/null)"
# Web terminal: ttyd with basic auth, each tab attaches to the same tmux session.
exec ttyd -i 127.0.0.1 -p 7682 -W -c "${WEB_USER:-admin}:${WEB_PASSWORD:?WEB_PASSWORD is required}" \
  -t titleFixed="codex-box" -t fontSize=14 \
  bash -lc 'exec tmux new -A -s main'
