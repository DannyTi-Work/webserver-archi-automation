#!/usr/bin/env bash
# scripts/users.sh — Hestia-style user accounts with OS-level isolation.
# Usage:
#   bash scripts/users.sh --json
#   bash scripts/users.sh create <user> [--role admin|user] [--password PASS]
#   bash scripts/users.sh ensure <user>       # repair a missing FPM pool
#   bash scripts/users.sh suspend <user>
#   bash scripts/users.sh unsuspend <user>
#   bash scripts/users.sh delete <user> [--yes] [--force]
#   bash scripts/users.sh passwd <user> [--password PASS]
#
# Each user gets a real Linux account, a dedicated PHP-FPM pool and a home
# directory. Domains/databases record an OWNER so they can be scoped to a user.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/preflight.sh
source "${SCRIPT_DIR}/../lib/preflight.sh"

USERS_DIR="/var/lib/wsa/users"
DOMAIN_META_DIR="/var/lib/wsa/databases"   # DB metadata lives here
SITE_META_DIR="/var/lib/wsa/sites"         # domain ownership metadata

valid_user() { [[ "${1:-}" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; }

# The panel verifies per-user logins by reading these hashes as PANEL_OS_USER.
panel_group() {
  local cfg="${REPO_ROOT}/config/panel.conf" value=""
  [[ -f "$cfg" ]] && value="$(grep -m1 '^PANEL_OS_USER=' "$cfg" 2>/dev/null | cut -d= -f2- || true)"
  value="${value#\"}"; value="${value%\"}"
  printf '%s' "${value:-wsa-panel}"
}

json_escape() {
  printf '%s' "${1:-}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' '
}

meta_path() { printf '%s/%s.meta' "$USERS_DIR" "$1"; }

meta_get() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2- || true
}

write_meta() {
  local user="$1" role="$2" state="$3" home_dir="$4" socket="$5" pool="$6"
  run_root install -d -m 0755 "$USERS_DIR"
  local tmp
  tmp="$(mktemp)"
  printf 'USER=%s\nROLE=%s\nSTATE=%s\nHOME_DIR=%s\nFPM_SOCKET=%s\nPOOL_CONF=%s\nDB_PREFIX=%s_\n' \
    "$user" "$role" "$state" "$home_dir" "$socket" "$pool" "$user" > "$tmp"
  run_root install -o root -g root -m 0644 "$tmp" "$(meta_path "$user")"
  rm -f "$tmp"
}

meta_set() {
  local file="$1" key="$2" value="$3" tmp
  tmp="$(mktemp)"
  awk -v k="$key" -v v="$value" '
    index($0, k "=") == 1 { print k "=" v; done = 1; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$file" > "$tmp"
  run_root install -o root -g root -m 0644 "$tmp" "$file"
  rm -f "$tmp"
}

php_pool_details() {
  PHPM_VER="$(php -r 'echo PHP_MAJOR_VERSION . "." . PHP_MINOR_VERSION;' 2>/dev/null || true)"
  [[ -n "$PHPM_VER" ]] || fail "cannot detect PHP version"
  PHPM_POOL_DIR="/etc/php/${PHPM_VER}/fpm/pool.d"
  PHPM_FPM_BIN="$(command -v "php-fpm${PHPM_VER}" || command -v php-fpm || true)"
  [[ -n "$PHPM_FPM_BIN" ]] || fail "php-fpm binary not found"
  PHPM_SERVICE="php${PHPM_VER}-fpm"
  # FPM socket must be reachable ONLY by the nginx worker. On nginx.org that
  # is 'nginx'; on the Ubuntu package it is 'www-data' (same UID as legacy
  # sites, so no separation is possible there — documented in PLAN.md).
  read -r NGINX_USER NGINX_GROUP < <(nginx_runtime_identity)
}

fpm_gate_and_reload() {
  config_test "php-fpm (user pool)" "$PHPM_FPM_BIN" -t
  # Panel requests are served BY this same php-fpm service. A synchronous
  # reload kills the worker handling the request, so the action completes but
  # the HTTP reply dies with 502. Detach the reload into its own session with
  # a short delay so the response is delivered first.
  setsid bash -c "sleep 2; /usr/bin/systemctl reload '${PHPM_SERVICE}'" \
    >/dev/null 2>&1 &
  info "scheduled PHP-FPM reload ($PHPM_SERVICE)"
}

# shadow-utils locks /etc/passwd (and /etc/group) while editing accounts. A
# concurrent useradd/userdel can make it fail with "cannot lock /etc/passwd;
# try again later". Retry briefly instead of failing the whole panel action.
account_op() {
  local label="$1"; shift
  local attempt out
  for attempt in 1 2 3 4 5; do
    if out="$(run_root "$@" 2>&1)"; then
      [[ -n "$out" ]] && printf '%s\n' "$out"
      return 0
    fi
    # shadow-utils prints "cannot lock /etc/passwd" both for real contention
    # and when the account files are read-only in a sandbox, so retry on the
    # message itself — a lock file may never be visible to us.
    if grep -qi 'cannot lock' <<<"$out" || [[ -f /etc/.pwd.lock || -f /etc/passwd.lock || -f /etc/group.lock ]]; then
      info "account database unavailable, retrying $label ($attempt/5)"
      sleep 2
    else
      [[ -n "$out" ]] && printf '%s\n' "$out" >&2
      return 1
    fi
  done
  [[ -n "$out" ]] && printf '%s\n' "$out" >&2
  warn "account database stayed unavailable while trying to $label — try again later"
  return 1
}

# Render a user's PHP-FPM pool from metadata. Used by create and by ensure
# (which repairs a missing pool, e.g. after an interrupted delete).
# The pool and its socket are owned by the tenant user: only the tenant's own
# nginx may connect; www-data and other local users cannot.
write_pool() {
  local user="$1" socket="$2" home_dir="$3" pool="$4" tmp
  tmp="$(mktemp)"
  cat > "$tmp" <<POOL
[${user}]
user = ${user}
group = ${user}
listen = ${socket}
listen.owner = ${user}
listen.group = ${user}
listen.mode = 0660
pm = ondemand
pm.max_children = 5
pm.process_idle_timeout = 10s
pm.max_requests = 500
chdir = ${home_dir}
php_admin_value[open_basedir] = /home/${user}:/tmp
POOL
  run_root install -o root -g root -m 0644 "$tmp" "$pool"
  rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# Tenant nginx lifecycle (per-user, systemd --user)
# ---------------------------------------------------------------------------

# Ensure the wsafront group exists; front nginx (www-data) joins it so it can
# connect to tenant sockets without being able to traverse tenant homes.
wsafront_ensure_group() {
  run_root getent group wsafront >/dev/null 2>&1 || run_root groupadd --system wsafront
  if ! id -nG www-data 2>/dev/null | tr ' ' '\n' | grep -qx wsafront; then
    run_root usermod -aG wsafront www-data
    info "added www-data to wsafront group"
  fi
  if ! id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qx wsafront; then
    run_root usermod -aG wsafront "$1"
    info "added $1 to wsafront group"
  fi
}

# Enable linger so the user's systemd --user manager survives logout and can
# start tenant nginx on boot.
enable_user_linger() {
  local user="$1"
  run_root loginctl enable-linger "$user" >/dev/null 2>&1 || true
  info "linger enabled for $user"
}

# Wait for the user's D-Bus socket so systemctl --user can connect.
wait_for_user_bus() {
  local user="$1" uid
  uid="$(id -u "$user")"
  local waited=0
  while [[ ! -S "/run/user/$uid/bus" && $waited -lt 30 ]]; do
    sleep 1
    waited=$((waited + 1))
  done
  if [[ ! -S "/run/user/$uid/bus" ]]; then
    fail "user bus not available for $user (uid $uid) — systemctl --user cannot connect"
  fi
}

# Run a systemctl --user command as the target user.
tenant_systemctl() {
  local user="$1"; shift
  local uid
  uid="$(id -u "$user")"
  wait_for_user_bus "$user"
  sudo -u "$user" env XDG_RUNTIME_DIR="/run/user/$uid" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
    systemctl --user "$@"
}

# Render the tenant's main nginx.conf (no `user` directive: master already runs
# as the tenant via systemd --user).
write_tenant_nginx_main() {
  local user="$1" tmp
  tmp="$(mktemp)"
  sed -e "s|__USER__|${user}|g" \
      "${REPO_ROOT}/templates/nginx-tenant.conf.tpl" > "$tmp"
  run_root install -o "$user" -g "$user" -m 0600 "$tmp" "/home/${user}/nginx/nginx.conf"
  rm -f "$tmp"
}

# Render a per-domain block included by the tenant nginx.
write_tenant_nginx_domain() {
  local user="$1" domain="$2" tmp
  tmp="$(mktemp)"
  sed -e "s|__USER__|${user}|g" \
      -e "s|__DOMAIN__|${domain}|g" \
      "${REPO_ROOT}/templates/nginx-tenant-domain.conf.tpl" > "$tmp"
  run_root install -o "$user" -g "$user" -m 0600 "$tmp" "/home/${user}/nginx/domains/${domain}.conf"
  rm -f "$tmp"
}

# Render the systemd --user unit for the tenant nginx.
write_tenant_systemd_unit() {
  local user="$1" tmp
  tmp="$(mktemp)"
  sed -e "s|__USER__|${user}|g" \
      "${REPO_ROOT}/templates/nginx-tenant.service.tpl" > "$tmp"
  run_root install -o "$user" -g "$user" -m 0644 "$tmp" \
    "/home/${user}/.config/systemd/user/nginx-tenant.service"
  rm -f "$tmp"
}

# Render tmpfiles.d entry so /run/web/<user> survives reboot.
write_tmpfiles_webuser() {
  local user="$1" tmp
  tmp="$(mktemp)"
  sed -e "s|__USER__|${user}|g" \
      "${REPO_ROOT}/templates/tmpfiles-webuser.conf.tpl" > "$tmp"
  run_root install -o root -g root -m 0644 "$tmp" "/etc/tmpfiles.d/wsa-webuser-${user}.conf"
  rm -f "$tmp"
  run_root systemd-tmpfiles --create "/etc/tmpfiles.d/wsa-webuser-${user}.conf"
}

# Start (or restart) the tenant nginx under systemd --user.
start_tenant_nginx() {
  local user="$1"
  write_tenant_systemd_unit "$user"
  tenant_systemctl "$user" daemon-reload
  if tenant_systemctl "$user" is-active --quiet nginx-tenant.service 2>/dev/null; then
    tenant_systemctl "$user" restart nginx-tenant.service
    info "tenant nginx restarted for $user"
  else
    tenant_systemctl "$user" enable --now nginx-tenant.service
    info "tenant nginx started for $user"
  fi
}

# Stop the tenant nginx (used by suspend/delete).
stop_tenant_nginx() {
  local user="$1"
  if tenant_systemctl "$user" is-active --quiet nginx-tenant.service 2>/dev/null; then
    tenant_systemctl "$user" stop nginx-tenant.service
    info "tenant nginx stopped for $user"
  else
    info "tenant nginx not active for $user"
  fi
}

# Count domains / databases owned by a user (from their metadata).
owned_count() {
  local user="$1" n=0 meta
  for meta in "$SITE_META_DIR"/*.meta "$DOMAIN_META_DIR"/*.meta; do
    [[ -f "$meta" ]] || continue
    [[ "$(grep -m1 '^OWNER=' "$meta" 2>/dev/null | cut -d= -f2-)" == "$user" ]] && n=$((n + 1))
  done
  printf '%s' "$n"
}

lock_user_dbs() {
  local user="$1" mode="$2" meta dbu
  for meta in "$SITE_META_DIR"/*.meta "$DOMAIN_META_DIR"/*.meta; do
    [[ -f "$meta" ]] || continue
    [[ "$(grep -m1 '^OWNER=' "$meta" 2>/dev/null | cut -d= -f2-)" == "$user" ]] || continue
    dbu="$(grep -m1 '^DB_USER=' "$meta" 2>/dev/null | cut -d= -f2-)"
    [[ -n "$dbu" ]] || continue
    if db_user_exists "$dbu"; then
      run_root mariadb -e "ALTER USER '$(sql_quote "$dbu")'@'localhost' ACCOUNT ${mode};"
      info "database user $dbu ${mode,,}"
    fi
  done
}

# ---------------------------------------------------------------------------
# --json: inventory for the panel's Users tab
# ---------------------------------------------------------------------------
if [[ "${1:-}" == "--json" ]]; then
  require_root
  printf '{"users":['
  first=1
  if [[ -d "$USERS_DIR" ]]; then
    for meta in "$USERS_DIR"/*.meta; do
      [[ -f "$meta" ]] || continue
      user="$(meta_get "$meta" USER)"
      [[ -n "$user" ]] || continue
      role="$(meta_get "$meta" ROLE)"; state="$(meta_get "$meta" STATE)"
      socket="$(meta_get "$meta" FPM_SOCKET)"
      (( first )) || printf ','
      first=0
      printf '{"user":"%s","role":"%s","state":"%s","socket":"%s","owned":%s,"os_user":%s}' \
        "$(json_escape "$user")" "$(json_escape "$role")" "$(json_escape "$state")" \
        "$(json_escape "$socket")" "$(owned_count "$user")" \
        "$(id -u "$user" >/dev/null 2>&1 && printf 1 || printf 0)"
    done
  fi
  printf ']}\n'
  exit 0
fi

cmd="${1:-}"
[[ -n "$cmd" ]] || { printf 'usage: users.sh <--json|create|ensure|suspend|unsuspend|delete|passwd> ...\n' >&2; exit 2; }
shift

case "$cmd" in
  create)
    user="${1:-}"
    valid_user "$user" || fail "invalid user name: '${user:-<empty>}' (lowercase letters/digits/-/_; max 32)"
    shift
    role="user"; pass=""
    while (( $# )); do
      case "$1" in
        --role) role="${2:-}"; shift 2 ;;
        --password) pass="${2:-}"; shift 2 ;;
        *) fail "unknown option: $1" ;;
      esac
    done
    [[ "$role" == "admin" || "$role" == "user" ]] || fail "invalid role: $role"
    require_root
    load_env || true
    [[ ! -f "$(meta_path "$user")" ]] || { info "user $user already managed — nothing to do"; exit 0; }
    if id -u "$user" >/dev/null 2>&1; then
      fail "Linux user $user already exists — refusing to take it over"
    fi
    php_pool_details
    home_dir="/home/${user}"
    socket="/run/php/${user}-fpm.sock"
    pool="${PHPM_POOL_DIR}/${user}.conf"

    info "creating Linux user $user"
    account_op "create user $user" useradd --home-dir "$home_dir" --create-home --shell /usr/sbin/nologin "$user" || \
      fail "could not create Linux user $user — account database may be locked"

    # The home itself is the isolation boundary: tenant owns it (rwx), no one
    # else can traverse (0700). The front nginx (www-data) reaches the tenant
    # only via the wsafront group on the socket — never via the home.
    run_root chown "${user}:${user}" "$home_dir"
    run_root chmod 0700 "$home_dir"

    if [[ -z "$pass" ]]; then
      pass="$(gen_password)"
      printf '%s\n' "$pass" > "${USERS_DIR}/${user}.password"
    fi
    run_root install -d -m 0700 "$USERS_DIR"
    run_root htpasswd -nbB "$user" "$pass" > "${USERS_DIR}/${user}.htpasswd"
    run_root chown "root:$(panel_group)" "${USERS_DIR}/${user}.htpasswd"
    run_root chmod 0640 "${USERS_DIR}/${user}.htpasswd"
    [[ -f "${USERS_DIR}/${user}.password" ]] && run_root chmod 0600 "${USERS_DIR}/${user}.password"

    write_pool "$user" "$socket" "$home_dir" "$pool"
    fpm_gate_and_reload

    # Tenant nginx: per-user systemd --user instance, master+workers as $user.
    wsafront_ensure_group "$user"
    enable_user_linger "$user"
    run_root install -o "$user" -g "$user" -m 0700 -d \
      "/home/${user}/nginx" \
      "/home/${user}/nginx/tmp" \
      "/home/${user}/nginx/domains" \
      "/home/${user}/.config/systemd/user"
    write_tenant_nginx_main "$user"
    write_tmpfiles_webuser "$user"
    start_tenant_nginx "$user"

    write_meta "$user" "$role" active "$home_dir" "$socket" "$pool"
    if [[ -f "${USERS_DIR}/${user}.password" ]]; then
      info "generated login password saved at ${USERS_DIR}/${user}.password (mode 600)"
    fi
    log "done: user $user (role $role, socket $socket)"
    ;;

  ensure)
    # Repair an existing managed user whose pool file went missing.
    user="${1:-}"
    valid_user "$user" || fail "invalid user: $user"
    [[ -f "$(meta_path "$user")" ]] || fail "user $user is not managed by WSA"
    require_root
    php_pool_details
    state="$(meta_get "$(meta_path "$user")" STATE)"
    [[ "$state" == "active" ]] || fail "user $user is $state — unsuspend it first"
    socket="$(meta_get "$(meta_path "$user")" FPM_SOCKET)"
    home_dir="$(meta_get "$(meta_path "$user")" HOME_DIR)"
    pool="$(meta_get "$(meta_path "$user")" POOL_CONF)"
    [[ -n "$socket" && -n "$pool" ]] || fail "incomplete metadata for user $user"
    need_write=0
    if [[ ! -f "$pool" ]]; then
      need_write=1
    else
      # Re-render when the socket ownership has drifted (e.g. after upgrading
      # from www-data-owned sockets to nginx-owned ones).
      cur_owner="$(grep -m1 '^listen.owner[[:space:]]*=' "$pool" | sed 's/^[^=]*=[[:space:]]*//')"
      cur_group="$(grep -m1 '^listen.group[[:space:]]*=' "$pool" | sed 's/^[^=]*=[[:space:]]*//')"
      [[ "$cur_owner" == "$user" && "$cur_group" == "$user" ]] || need_write=1
    fi
    if (( need_write )); then
      write_pool "$user" "$socket" "${home_dir:-/home/$user}" "$pool"
      fpm_gate_and_reload
      info "PHP-FPM pool for $user written (socket owner $user, group $user)"
    else
      info "PHP-FPM pool already present and current for $user"
    fi
    id -u "$user" >/dev/null 2>&1 || fail "Linux user $user is missing — recreate the user"
    # Repair home ownership/permissions too, not just the pool.
    if [[ -n "${home_dir:-}" && -d "$home_dir" ]]; then
      run_root chown "${user}:${user}" "$home_dir"
      run_root chmod 0700 "$home_dir"
    fi
    # Ensure tenant nginx runtime dirs and config exist.
    wsafront_ensure_group "$user"
    enable_user_linger "$user"
    run_root install -o "$user" -g "$user" -m 0700 -d \
      "/home/${user}/nginx" \
      "/home/${user}/nginx/tmp" \
      "/home/${user}/nginx/domains" \
      "/home/${user}/.config/systemd/user"
    write_tenant_nginx_main "$user"
    write_tmpfiles_webuser "$user"
    start_tenant_nginx "$user"
    for _wait in 1 2 3 4 5; do
      [[ -S "$socket" ]] && break
      sleep 1
    done
    [[ -S "$socket" ]] || warn "socket $socket not present yet — pool will start on first use"
    log "done: user $user ready"
    ;;

  suspend|unsuspend)
    user="${1:-}"
    valid_user "$user" || fail "invalid user: $user"
    [[ -f "$(meta_path "$user")" ]] || fail "user $user is not managed by WSA"
    require_root
    php_pool_details
    state="active"; src_suffix=""; dst_suffix=""
    if [[ "$cmd" == "suspend" ]]; then
      state="suspended"; src_suffix=""; dst_suffix=".disabled"
      lock_user_dbs "$user" LOCK
    else
      src_suffix=".disabled"; dst_suffix=""
      lock_user_dbs "$user" UNLOCK
    fi
    pool="$(meta_get "$(meta_path "$user")" POOL_CONF)"
    if [[ -n "$pool" && -f "${pool}${src_suffix}" ]]; then
      run_root mv -f "${pool}${src_suffix}" "${pool}${dst_suffix}"
      info "PHP-FPM pool ${pool}${dst_suffix:-} ${state}"
      fpm_gate_and_reload
    else
      info "no pool file to ${cmd} for $user"
    fi

    # Suspend stops the tenant nginx; unsuspend restarts it.
    if [[ "$cmd" == "suspend" ]]; then
      stop_tenant_nginx "$user"
    else
      start_tenant_nginx "$user"
    fi

    meta_set "$(meta_path "$user")" STATE "$state"
    log "done: user $user $state"
    ;;

  delete)
    user="${1:-}"
    valid_user "$user" || fail "invalid user: $user"
    shift
    assume_yes=0; force=0
    while (( $# )); do
      case "$1" in
        --yes) assume_yes=1; shift ;;
        --force) force=1; shift ;;
        *) fail "unknown option: $1" ;;
      esac
    done
    [[ -f "$(meta_path "$user")" ]] || fail "user $user is not managed by WSA"
    require_root
    php_pool_details
    count="$(owned_count "$user")"
    if (( count > 0 )) && (( ! force )); then
      fail "user $user still owns $count resource(s) — remove them first or use --force"
    fi
    if (( ! assume_yes )); then
      warn "about to PERMANENTLY delete user: $user"
      printf 'type the user name to confirm: '
      read -r confirm
      [[ "$confirm" == "$user" ]] || fail "confirmation did not match — nothing deleted"
    fi
    pool="$(meta_get "$(meta_path "$user")" POOL_CONF)"
    for p in "$pool" "${pool}.disabled"; do
      [[ -n "$p" && -f "$p" ]] && run_root rm -f "$p"
    done
    fpm_gate_and_reload

    # Tear down tenant nginx: stop the user service, remove its configs.
    stop_tenant_nginx "$user"
    run_root rm -f "/etc/tmpfiles.d/wsa-webuser-${user}.conf"
    run_root systemd-tmpfiles --clean "/etc/tmpfiles.d/wsa-webuser-${user}.conf" 2>/dev/null || true
    run_root rm -rf "/home/${user}/nginx" "/home/${user}/.config/systemd/user/nginx-tenant.service"
    if id -u "$user" >/dev/null 2>&1; then
      account_op "delete user $user" userdel -r "$user" || warn "could not remove Linux user $user — remove it manually"
    fi
    run_root rm -f "$(meta_path "$user")" "${USERS_DIR}/${user}.htpasswd" "${USERS_DIR}/${user}.password"
    log "done: user $user deleted"
    ;;

  passwd)
    user="${1:-}"
    valid_user "$user" || fail "invalid user: $user"
    shift
    pass=""
    while (( $# )); do
      case "$1" in
        --password) pass="${2:-}"; shift 2 ;;
        *) fail "unknown option: $1" ;;
      esac
    done
    [[ -f "$(meta_path "$user")" ]] || fail "user $user is not managed by WSA"
    [[ -n "$pass" ]] || fail "--password is required"
    require_root
    run_root install -d -m 0700 "$USERS_DIR"
    run_root htpasswd -nbB "$user" "$pass" > "${USERS_DIR}/${user}.htpasswd"
    run_root chown "root:$(panel_group)" "${USERS_DIR}/${user}.htpasswd"
    run_root chmod 0640 "${USERS_DIR}/${user}.htpasswd"
    log "done: password updated for $user"
    ;;

  *)
    printf 'usage: users.sh <--json|create|ensure|suspend|unsuspend|delete|passwd> ...\n' >&2
    exit 2
    ;;
esac
