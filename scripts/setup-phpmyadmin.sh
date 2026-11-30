#!/usr/bin/env bash
# scripts/setup-phpmyadmin.sh — install phpMyAdmin under the panel path.
# Usage: bash scripts/setup-phpmyadmin.sh
#   Requires config/panel.conf with PHPMYADMIN_ENABLED="1". Safe to re-run.
#   The panel session gates /_wsa-admin/phpmyadmin/ via nginx auth_request;
#   phpMyAdmin itself uses cookie auth with each user's managed DB credentials.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"
require_root

log "== setup-phpmyadmin.sh =="

conf() {
  local key="$1" line val
  line="$(grep -m1 "^${key}=" "${REPO_ROOT}/config/panel.conf" 2>/dev/null || true)"
  [[ -n "$line" ]] || return 1
  val="${line#*=}"
  val="${val#\"}"; val="${val%\"}"
  val="${val#\'}"; val="${val%\'}"
  printf '%s' "$val"
}

install_if_changed() {
  local src="$1" dest="$2" mode="$3"
  if run_root test -f "$dest" && run_root cmp -s "$src" "$dest"; then
    info "unchanged: $dest"
    return 1
  fi
  run_root install -m "$mode" "$src" "$dest"
  info "installed: $dest"
  return 0
}

pkg_installed() {
  dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

CONFIG="${REPO_ROOT}/config/panel.conf"
[[ -f "$CONFIG" ]] || fail "config/panel.conf missing"
enabled="$(conf PHPMYADMIN_ENABLED || printf '0')"
[[ "$enabled" == "1" ]] || { info "PHPMYADMIN_ENABLED is not 1 — nothing to do"; exit 0; }

PANEL_ROOT="$(conf PANEL_ROOT || printf '/srv/wsa-panel/public')"
ADMIN_PATH="$(conf ADMIN_PATH || printf '/_wsa-admin')"
PANEL_OS_USER="$(conf PANEL_OS_USER || printf 'wsa-panel')"
PHP_FPM_SOCKET="$(conf PHP_FPM_SOCKET || printf '/run/php/wsa-panel.sock')"
DB_SOCKET="$(conf DB_SOCKET || printf '/run/mysqld/mysqld.sock')"
BLOWFISH_FILE="$(conf PHPMYADMIN_BLOWFISH_FILE || printf '/etc/wsa/phpmyadmin-blowfish.key')"
PMA_TEMP_DIR="$(conf PHPMYADMIN_TEMP_DIR || printf '/var/lib/wsa-panel/phpmyadmin/tmp')"
PMA_CONF_DIR="$(conf PHPMYADMIN_CONF_DIR || printf '/etc/phpmyadmin/conf.d')"
PMA_SOURCE="$(conf PHPMYADMIN_SOURCE || printf '/usr/share/phpmyadmin')"
PHPMYADMIN_BODY_SIZE="$(conf PHPMYADMIN_BODY_SIZE || printf '16m')"
DBC_CONF="$(conf PHPMYADMIN_DBC_CONF || printf '/etc/dbconfig-common/phpmyadmin.conf')"

[[ -n "$PANEL_ROOT" && "$PANEL_ROOT" == /* && "$PANEL_ROOT" != "/" ]] || fail "unsafe PANEL_ROOT: '$PANEL_ROOT'"
[[ -n "$ADMIN_PATH" && "$ADMIN_PATH" == /* && "$ADMIN_PATH" != "/" ]] || fail "unsafe ADMIN_PATH: '$ADMIN_PATH'"
[[ "$PHP_FPM_SOCKET" == /run/php/* ]] || fail "unsafe PHP_FPM_SOCKET: '$PHP_FPM_SOCKET'"
[[ "$PMA_SOURCE" == /usr/share/phpmyadmin* ]] || fail "unsafe PHPMYADMIN_SOURCE: '$PMA_SOURCE'"

# ---------------------------------------------------------------------------
# 1. Package
# ---------------------------------------------------------------------------
if ! pkg_installed phpmyadmin; then
  info "installing phpmyadmin package"
  # A previous install can leave /etc/phpmyadmin/config.inc.php behind; without
  # these options dpkg stops at a conffile prompt even in noninteractive mode.
  run_root env DEBIAN_FRONTEND=noninteractive apt-get \
    -o Dpkg::Options::=--force-confold \
    -o Dpkg::Options::=--force-confdef \
    install -y phpmyadmin
else
  info "phpmyadmin package already installed"
fi
[[ -f "${PMA_SOURCE}/index.php" ]] || fail "phpMyAdmin source missing: ${PMA_SOURCE}/index.php"

# The package's main config is a conffile owned by root:1001 with mode 0640;
# PHP-FPM runs as PANEL_OS_USER, which cannot read it. phpMyAdmin aborts with
# "Existing configuration file is not readable" until this is corrected.
PMA_MAIN_CONFIG="$(dirname -- "$PMA_CONF_DIR")/config.inc.php"
if run_root test -f "$PMA_MAIN_CONFIG"; then
  run_root chown "root:${PANEL_OS_USER}" "$PMA_MAIN_CONFIG"
  run_root chmod 0640 "$PMA_MAIN_CONFIG"
fi

# ---------------------------------------------------------------------------
# 2. Blowfish secret (kept across re-runs, never in the repo)
# ---------------------------------------------------------------------------
run_root install -d -m 0750 "$(dirname -- "$BLOWFISH_FILE")"
secret_len=0
if run_root test -s "$BLOWFISH_FILE"; then
  secret_len="$(run_root cat "$BLOWFISH_FILE" | tr -d '\r\n' | wc -c | tr -d ' ')"
fi
if [[ "$secret_len" != "32" ]]; then
  # phpMyAdmin expects exactly 32 bytes; longer keys produce a warning and
  # earlier versions of this script generated 38–48 characters.
  secret_tmp="$(mktemp)"
  printf '%s\n' "$(gen_password 32)" > "$secret_tmp"
  run_root install -o root -g root -m 0600 "$secret_tmp" "$BLOWFISH_FILE"
  rm -f "$secret_tmp"
  info "generated 32-byte phpMyAdmin Blowfish secret: $BLOWFISH_FILE"
else
  info "Blowfish secret already 32 bytes: $BLOWFISH_FILE"
fi

# ---------------------------------------------------------------------------
# 3. Writable temp directory owned by the panel account
# ---------------------------------------------------------------------------
run_root install -d -o "$PANEL_OS_USER" -g "$PANEL_OS_USER" -m 0700 "$PMA_TEMP_DIR"

# ---------------------------------------------------------------------------
# 4. Render the phpMyAdmin drop-in config
# ---------------------------------------------------------------------------
tpl="${REPO_ROOT}/templates/phpmyadmin-config.php.tpl"
[[ -f "$tpl" ]] || fail "template missing: $tpl"
secret="$(run_root cat "$BLOWFISH_FILE" | tr -d '\r\n')"
[[ -n "$secret" ]] || fail "Blowfish secret is empty"
[[ "$secret" != *"'"* ]] || fail "Blowfish secret contains a quote — refusing to render"

# Use the account dbconfig-common created (phpmyadmin@localhost) for phpMyAdmin's
# own configuration-storage tables. A stale Hestia conf.d file may still point
# at a non-existent 'pma' user; our drop-in is loaded last and overrides it.
dbc_value() {
  local raw
  raw="$(run_root grep -m1 "^${1}=" "$DBC_CONF" 2>/dev/null | cut -d= -f2- || true)"
  raw="${raw#\'}"; raw="${raw%\'}"
  raw="${raw#\"}"; raw="${raw%\"}"
  printf '%s' "$raw"
}
control_user="$(dbc_value dbc_dbuser)"
control_pass="$(dbc_value dbc_dbpass)"
control_db="$(dbc_value dbc_dbname)"
if [[ -n "$control_user" && -n "$control_pass" && -n "$control_db" ]]; then
  [[ "$control_user" =~ ^[A-Za-z0-9_]{1,32}$ ]] || fail "unsafe dbconfig-common db user"
  [[ "$control_db" =~ ^[A-Za-z0-9_]{1,60}$ ]] || fail "unsafe dbconfig-common db name"
  [[ "$control_pass" != *"'"* && "$control_pass" != *'\'* && "$control_pass" != *'|'* ]] || \
    fail "unsafe dbconfig-common password characters — refusing to render"
  info "configuration storage: ${control_user}@localhost / ${control_db}"
else
  info "dbconfig-common control account unavailable — leaving storage unconfigured"
fi

rendered="$(mktemp)"
sed -e "s|__BLOWFISH_SECRET__|${secret}|g" \
    -e "s|__DB_SOCKET__|${DB_SOCKET}|g" \
    -e "s|__TEMP_DIR__|${PMA_TEMP_DIR}|g" \
    -e "s|__CONTROLUSER__|${control_user}|g" \
    -e "s|__CONTROLPASS__|${control_pass}|g" \
    -e "s|__CONTROLDB__|${control_db}|g" \
    "$tpl" > "$rendered"
run_root install -d -m 0755 "$PMA_CONF_DIR"
changed=0
if install_if_changed "$rendered" "${PMA_CONF_DIR}/99-wsa.php" 0640; then changed=1; fi
run_root chown "root:${PANEL_OS_USER}" "${PMA_CONF_DIR}/99-wsa.php"
run_root chmod 0640 "${PMA_CONF_DIR}/99-wsa.php"
rm -f "$rendered"

# ---------------------------------------------------------------------------
# 5. Symlink the package source into the admin path
# ---------------------------------------------------------------------------
link="${PANEL_ROOT%/}${ADMIN_PATH%/}/phpmyadmin"
if run_root test -L "$link"; then
  info "phpMyAdmin link already present: $link"
elif run_root test -e "$link"; then
  fail "$link exists and is not a symlink — refusing to replace it"
else
  run_root ln -s "$PMA_SOURCE" "$link"
  changed=1
  info "linked $link -> $PMA_SOURCE"
fi

# ---------------------------------------------------------------------------
# 6. Gate file + config test + conditional reload
# ---------------------------------------------------------------------------
gate_src="${SCRIPT_DIR}/panel/pma-auth.php"
[[ -f "$gate_src" ]] || fail "gate file missing: $gate_src"
gate_dest="${PANEL_ROOT%/}${ADMIN_PATH%/}/pma-auth.php"
if install_if_changed "$gate_src" "$gate_dest" 0640; then changed=1; fi
run_root chown "root:${PANEL_OS_USER}" "$gate_dest"
run_root chmod 0640 "$gate_dest"

config_test "nginx (phpMyAdmin)" nginx -t
if (( changed )); then
  reload_service nginx
else
  info "phpMyAdmin unchanged — nginx not reloaded"
fi

log ""
log "== phpMyAdmin setup complete =="
info "URL: https://$(conf PANEL_DOMAIN):$(conf PANEL_PORT)${ADMIN_PATH}/phpmyadmin/"
info "Open it while signed in to the panel; then log in with a managed DB user/password."
