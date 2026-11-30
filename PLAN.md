	# Web Server Architecture Automation — Plan

**Goal:** Automate installation of a LEMP stack (Linux, Nginx, MariaDB, PHP-FPM) with support for multiple web domains on a single VPS. LAMP may come later.

**Implementation decisions (revised):**
- Tool: **Bash shell scripts** with a small shared library — no Ansible, no Python dependency
- Scope: **single VPS**; scripts are executed **on the VPS itself** (in the VPS terminal, via provider console or an SSH terminal session). The repo is copied onto the VPS and the scripts run there; no client-side / remote SSH installer.
- First iteration: **LEMP only** (LAMP later, reusing the same vhost model)
- TLS: **Let's Encrypt certbot** with real domains (staging endpoint first)
- Test target: **fresh VPS per test run** (reset from snapshot between runs)
- Target OS: **Ubuntu 24.04 LTS**
- Domain isolation: **per-domain docroot + access/error logs + dedicated MariaDB database and user** (shared PHP-FPM pool for phase 1)
- Domain input: **CLI arguments** (`add-domain.sh <domain>`), with an optional `config/domains.conf` list for batch runs
- Secrets: local `.env` file, `chmod 600`, gitignored (no Ansible Vault)
- Idempotency: hand-written guards (check before create); config tests gate every reload

**Tradeoff:** shell scripts have no state engine, so the preflight checks and smoke tests are the safety net. Keep every mutation guarded by a check.

---

## Preflight checks — run before any script does work

Every script starts by sourcing `lib/preflight.sh` and calling `preflight_check <profile>` before touching the system. A standalone `scripts/preflight.sh` lets the client check requirements first:

```bash
bash scripts/preflight.sh
```

**Behavior:** run all checks, print `[OK] / [WARN] / [FAIL]` lines with actionable messages, then exit 1 if any check failed. Nothing mutates the system until preflight passes.

**Profiles:**

| Script                      | Profile      | Checks applied                                                                 |
| --------------------------- | ------------ | ------------------------------------------------------------------------------ |
| `preflight.sh`              | `base`       | Execution context, OS, package manager, panel/stack conflicts, resources       |
| `setup.sh`                  | `base`       | Same as above                                                                  |
| `add-domain.sh <domain>`    | `add-domain` | `base` + domain format, DNS, ports, duplicate-domain **hard fail**              |
| `tls.sh <domain>`           | `tls`        | `domain` + LE reachability, NTP sync; duplicate domain only warns              |
| `remove-domain.sh <domain>` | `domain`     | Same safety checks before removal; duplicate domain only warns                 |

### 1. Execution context
- Running as root (or with working `sudo`)
- Not inside a container (`systemd-detect-virt`, `/proc/1/comm`) — Docker/LXC is not a valid target for real systemd services
- Supported architecture (`x86_64`, `aarch64`)

### 2. OS
- Read `/etc/os-release`: require `ID=ubuntu`, `VERSION_ID=24.04` (optional later: `debian 12`)
- Unsupported OS/version → fail immediately with the supported-version list

### 3. Package manager
- `apt-get` and `dpkg` present, apt sources reachable, no held lock (`/var/lib/dpkg/lock-frontend`)
- Unsupported package manager (dnf/yum/etc.) → fail with "unsupported platform" message
- Required CLI tools present: `curl`, `dig`/`nslookup`, `systemctl`, `ss`

### 4. Control panel & conflicting stack
- Detect installed panels by path: cPanel (`/usr/local/cpanel`), Plesk (`/usr/local/psa`), CyberPanel (`/usr/local/CyberPanel`), aaPanel (`/www/server/panel`), Webmin (`/usr/share/webmin`), ISPConfig, Hestia, CloudPanel
- **If any panel is found → hard fail.** Panels own nginx/Apache/DB config and overwrite generated vhosts. Message must tell the client to use a clean VPS or the panel's own API
- Detect pre-existing stack packages (`nginx`, `apache2`, `mariadb-server`, `mysql-server`, `php*-fpm`) and listeners on ports 80/443 via `ss -ltnp` → fail or warn, naming the offending process
- Detect leftovers from a previous run (`/etc/nginx/sites-enabled/*`, `/etc/nginx/conf.d/<domain>.conf`, `/var/www/<domain>`) → **hard fail** on the `add-domain` profile, warn on `domain`/`tls` (those need an existing domain)

### 5. Network / TLS prerequisites (domain + TLS profiles)
- Domain format valid; DNS A/AAAA resolves to the VPS public IP (`dig +short`)
- Outbound HTTPS reachable to the Let's Encrypt directory (staging vs production based on `LE_STAGING`)
- Clock/NTP sync OK (`timedatectl show -p NTP --value`) — otherwise cert issuance fails
- Ports 80/443 reachable through the cloud security group (documented client-side check; cannot be verified from inside the VPS)

### 6. Resources
- At least ~2 GB free on `/`, ~1 GB RAM recommended (warn, do not block)

---

## Test-first order

Testing comes before automation. The manual pass on a clean machine defines the acceptance criteria; the shell scripts are then the repeatable version of that pass.

```
Phase 0 → Phase 1 → Phase 2 → Phase 3 → Phase 4 → Phase 5 → Phase 6 → Phase 7 → Phase 8
```

---

## Phase 0 — Test harness & manual baseline

The "check first" phase. Verify environment and a hand-installed baseline before writing any automation.

Phase 0 is performed on the VPS itself, not on the developer's machine. From your dev machine (e.g. CachyOS) you only edit files, copy the repo to the VPS, and write `tests/manual-baseline.md`; all commands below run in the VPS terminal. A provider web console is fine — SSH is just a way to open that same terminal.

- [x] Provision a fresh Ubuntu 24.04 VPS; snapshot it (or note the provider image ID) so every test run starts from zero
- [ ] Point DNS A/AAAA records for 2–3 test domains at the VPS IP; verify resolution with `dig`
- [x] Open ports 22/80/443 in the cloud security group **and** UFW
- [x] Verify system time sync (chrony) — TLS issuance and logs depend on it
- [x] Confirm no control panel is installed (preflight will enforce this later)
- [ ] Update apt and install LEMP **by hand**; document every command in `tests/manual-baseline.md`
- [ ] Confirm the manual baseline with smoke checks:
  - [ ] `nginx -t` passes and reload works
  - [ ] A PHP page renders (`phpinfo()` or equivalent marker)
  - [ ] PHP connects to MariaDB
  - [ ] Each test domain serves its own content
- [x] Record the exact end-state checklist — this becomes the automation's acceptance criteria

> Progress note: the VPS was verified as a clean Ubuntu 24.04.5 (no panel/stack), UFW active with 22/80/443, NTP synchronized. `tests/manual-baseline.md` documents the intended hand-install commands and the end-state checklist. The by-hand install and the manual smoke pass were replaced by the Phase 2 automation; a provider snapshot was not taken before those changes. DNS records for the test domains are still to be confirmed with `dig`.

---

## Phase 1 — Repo scaffold

- [x] `lib/common.sh` — shared helpers: logging (`log/info/warn/fail`), `require_root`, `config_test`, `db_user_exists`, idempotent append/create helpers, password generation
- [x] `lib/preflight.sh` — preflight functions + `preflight_check <profile>` runner (see above)
- [x] `scripts/preflight.sh` — standalone entry point
- [x] `config/.env.example` — DB credentials template; real `.env` is `chmod 600` and gitignored
- [x] `config/domains.conf` — optional one-domain-per-line list for batch runs
- [x] `.gitignore` — `.env`, `*.retry`, local secrets
- [x] `README.md` — prerequisites and quick protocols

---

## Phase 2 — `scripts/setup.sh` (base + LEMP)

- [x] Call `preflight_check base` at the top
- [x] apt update, base packages (`curl`, `ca-certificates`, `dnsutils`, `unzip`, `git`)
- [x] UFW: allow SSH/80/443, enable if not already
- [x] chrony: install, enable, verify sync
- [x] nginx: install, enable/start; remove default site when appropriate
- [x] MariaDB: install, enable/start, harden — root via unix_socket auth, drop anonymous users and test database
- [x] PHP-FPM + `php-mysql` + common extensions (curl, mbstring, xml, zip, gd, intl — adjust to need)
- [x] Every service change gated: `nginx -t && systemctl reload nginx`, `php-fpm -t && systemctl reload php*-fpm`
- [x] Idempotency: installed packages and existing config are detected and skipped, never duplicated

---

## User accounts (Hestia-style isolation)

- [x] `scripts/users.sh` — create/list/suspend/unsuspend/delete/passwd; real Linux user + home, dedicated PHP-FPM pool tested with `php-fpm -t`, bcrypt hash in gitignored `/var/lib/wsa/users/`, metadata records role/state/socket/DB prefix
- [x] Suspend disables the FPM pool (fail-closed) and locks the user's DB accounts; unsuspend restores both
- [x] `add-domain.sh --owner USER` uses `/var/www/<user>/<domain>`, the user's FPM socket and prefixed DB names; `databases.sh create --owner USER` prefixes DB names
- [x] Per-domain ownership metadata (`/var/lib/wsa/sites/<domain>.meta`); status/smoke/remove read DOCROOT from it; existing untagged sites stay legacy and report owner `admin`
- [x] Panel Users tab: inventory, create/suspend/unsuspend/delete, owner columns and selectors in Domains/Databases tabs

## Next plan — per-user access and harder isolation

> Since the password isn't wired to anything yet, the cheapest high-value next step is per-user login — the bcrypt hashes are already there, so it's a login form plus role checks in `actions.php` and filtering the tabs by owner. After that, tightening docroots to `0750` would turn the read isolation on too.

- [x] Replace the single shared Basic Auth gate with per-user login using the bcrypt hashes in `/var/lib/wsa/users/<user>.htpasswd`: `login.php`, `logout.php`, session and role checks in `scripts/panel/actions.php`
- [x] Scope the panel to the signed-in user: admin sees all domains/databases/users; a normal `user` only sees and manages resources whose `OWNER` matches. Domains, Databases, the user selector and every action endpoint are filtered/checked server-side
- [x] Keep `admin` as a full-access role; sessions are rechecked against the user's `STATE` on every request, so suspend/delete takes effect immediately. The session cookie path `/_wsa-admin` also carries identity into a future phpMyAdmin under that path
- [x] Tighten per-user docroots to `0750` and regular files to `0640`. The group is the nginx **worker** group (`nginx` on nginx.org layouts, `www-data` on the Ubuntu package), so only nginx can read static files; `www-data` and other local users cannot. `wp-config.php` is forced back to `0640` on every re-run.
- [x] Per-user PHP-FPM sockets are now owned by the nginx worker user/group (`listen.owner` / `listen.group`, mode `0660`), so `www-data` can no longer connect to tenant pools or inject a `/tmp/evil.php` FastCGI request. Sites owned by the same user still share one identity (documented limitation).

### Local-attack hardening (implemented)

- [x] Panel PHP-FPM runs as a dedicated system account `wsa-panel`, never `www-data`
- [x] Dedicated panel pool/socket `/run/php/wsa-panel.sock`, owned `wsa-panel:<nginx-group>` `0660`; only the nginx worker can connect
- [x] Passwordless sudo grant moved from `www-data` to `wsa-panel` (`config/sudoers-panel.conf.example`, rendered by `setup-panel.sh`)
- [x] Panel PHP files, `config.local.php`, action log and session secret are `root:wsa-panel`; htpasswd stays `root:www-data` so nginx can still enforce Basic Auth
- [x] `setup-panel.sh` now gates the panel vhost with `nginx -t` + conditional reload
- [x] `uninstall-panel.sh` removes the panel pool, reloads FPM/nginx and keeps the (now unprivileged) service account
- [ ] Move the panel FPM pool into its own systemd service so the `ProtectSystem=no` drop-in no longer applies to tenant pools (follow-up)
- [ ] Add per-pool `open_basedir` and a private temp/session dir so socket regressions cannot be exploited via `/tmp` (follow-up)
- [ ] Re-run the core domain / database / user test cycle through the GUI after each change; confirm create, delete, suspend and unsuspend through the real panel, not only CLI harnesses

## Next plan — phpMyAdmin under the panel path (plan only, not implemented)

> Integrate the distro `phpmyadmin` package into the existing panel listener at `https://<PANEL_DOMAIN>:<PANEL_PORT>/_wsa-admin/phpmyadmin/`, reusing its TLS certificate, Basic Auth and `limit_req` zone. No new vhost, no new port, no MariaDB root credentials anywhere in config. Users log in with their own managed DB user/password.

- [ ] Add `scripts/setup-phpmyadmin.sh`: idempotent, `require_root`, sources `lib/common.sh`, reads `config/panel.conf` with the same `conf()` pattern used by `setup-panel.sh` and `uninstall-panel.sh` (move that helper into `lib/common.sh` to stop duplicating it). Validate `PANEL_DOMAIN`, `PANEL_PORT`, `ADMIN_PATH`, `PANEL_ROOT` before doing any work.
- [ ] Install via `ensure_packages phpmyadmin` (candidate `4:5.2.1+dfsg-3` from noble/universe; `mysqli`, `mbstring`, `xml`, `gd`, `openssl` are already present). Do not download an upstream tarball or add Python/Ansible.
- [ ] Generate and keep a Blowfish secret at `/etc/wsa/phpmyadmin-blowfish.key`, mode `0640`, owner `root:wsa-panel`; gitignored, preserved on re-runs.
- [ ] Add `templates/phpmyadmin-config.inc.php.tpl` → installed under `/etc/wsa/` or `/etc/phpmyadmin/`: `auth_type = 'cookie'`, `host = 'localhost'`, `extension = 'mysqli'`, `AllowNoPassword = false`, `$cfg['TempDir']` pointing at a writable `/var/lib/wsa-panel/phpmyadmin/tmp` owned by `wsa-panel`, and the Blowfish secret injected from the file. No DB passwords and no root account in config — root stays unix_socket-only.
- [ ] Make phpMyAdmin reachable at `${PANEL_ROOT}${ADMIN_PATH}/phpmyadmin` with a symlink to `/usr/share/phpmyadmin` so apt upgrades are picked up; redirect writable temp/cache dirs into the panel account's private dir. Rely on the existing nginx rules: static assets (CSS/JS/images) are served by the `location __ADMIN_PATH__/` prefix rule, `.php` files by the existing FastCGI regex into `/run/php/wsa-panel.sock`.
- [ ] Add a dedicated phpMyAdmin `.php` location **before** the general admin `.php` regex in `templates/nginx-panel.conf.tpl`: inherit Basic Auth and `limit_req`, keep `fastcgi_read_timeout 600`, and raise `client_max_body_size` (e.g. 16–64m) so SQL dumps can be imported. Keep the existing `nginx -t` gate and conditional reload.
- [ ] Add optional settings to `config/panel.conf.example`: `PHPMYADMIN_ENABLED`, `PHPMYADMIN_PATH`, `PHPMYADMIN_TEMP_DIR`, `PHPMYADMIN_BLOWFISH_FILE`, `PHPMYADMIN_BODY_SIZE` — all with defaults so existing `panel.conf` files keep working unchanged.
- [ ] Add a "phpMyAdmin" link in the Databases tab of `scripts/panel/index.php` pointing to the relative URL `phpmyadmin/`; add small `.link-button` styling and confirm the delegated form-submit handler ignores plain links.
- [ ] Extend `scripts/uninstall-panel.sh` to back up and remove the phpMyAdmin symlink, config, secret and temp dir (the nginx location goes away with the vhost). Leave the apt package installed unless a new `--purge-phpmyadmin` flag is passed.
- [ ] Document in `docs/USAGE.md`: the URL, that nginx Basic Auth and phpMyAdmin cookie login are two independent layers, how to find a managed DB user/password (`databases.sh --json` gives the `.env` key), the import size limit, and that root DB credentials are deliberately never configured.
- [ ] Verify: `bash -n` on all changed scripts; run setup on the VPS; `nginx -t`; load the URL under Basic Auth; log in with an existing managed DB user/password; confirm static assets load and a read query works; confirm an existing panel action still succeeds; grep the generated config to prove no DB password or root credential is stored.
- [ ] Record the remaining risks: phpMyAdmin login failures are app-level and are not seen by the existing fail2ban `nginx-http-auth` jail; apt security updates must be kept current; sites owned by the same WSA user still share one DB login scope.

## Database management module

- [x] `scripts/databases.sh` — independent DB lifecycle: `--json` inventory, `create`, `delete`, `attach`; metadata under `/var/lib/wsa/databases/*.meta` tracks owner and attached domain
- [x] `add-domain.sh --db <name>` connects an existing managed (possibly empty) database to a new WordPress/static site; default still auto-creates a dedicated DB
- [x] `remove-domain.sh --keep-db` detaches instead of dropping; a managed DB attached to a domain is never dropped by domain removal
- [x] Panel **Databases** tab: inventory, create/delete, attach to an existing WordPress site; Add domain has a Database dropdown for deploy-time connection (Hestia-style modular linking)

## Phase 3 — `scripts/add-domain.sh <domain>` (core feature)

- [x] Call `preflight_check add-domain` at the top (DNS must resolve; duplicate domain = hard fail)
- [x] Docroot `/var/www/<domain>/public_html` with correct ownership/mode
- [x] Marker file in docroot (e.g. `<h1><domain></h1>` or `marker.txt`) so smoke tests can prove which site answered
- [x] Per-domain access/error logs
- [x] nginx vhost from `templates/nginx-vhost.conf.tpl`: `server_name`, `root`, logs, PHP-FPM fastcgi pass
- [x] Enable site (`sites-available` → `sites-enabled`; on nginx.org layout the vhost goes in `conf.d/` directly)
- [x] Dedicated MariaDB database + least-privilege user (`GRANT ALL ON <db>.* TO '<user>'@'localhost'`) with credentials from `.env` or generated and stored there
- [x] `nginx -t` gate → conditional reload; never a blind restart
- [x] Idempotency: skip site/DB/user creation when they already exist
- [x] Accept domain as CLI argument; optional batch mode reading `config/domains.conf`

---

## Phase 4 — `scripts/tls.sh <domain>` (certbot)

- [x] Call `preflight_check tls` at the top (DNS + LE reachability + NTP)
- [x] Install certbot + nginx plugin if absent
- [x] Issue one cert per domain: `certbot --nginx -d <domain> [-d www.<domain>]` (www only when it resolves). If a valid cert already exists but the vhost lost its TLS directives (e.g. after remove + add), render `templates/nginx-vhost-tls.conf.tpl` to re-install it **without re-issuing** — no Let's Encrypt quota is consumed and HTTP gets a 301 → HTTPS redirect
- [x] First passes against the Let's Encrypt **staging endpoint** to avoid production rate limits; toggle with `LE_STAGING=1`
- [x] Flip to production once staging is green
- [x] Verify renewal: `certbot renew --dry-run` (all-domain check via `--renew-dry-run`). A per-domain `tls.sh <domain>` run scopes its dry-run to that lineage with `--cert-name` so it never simulates renewal of other domains' certificates
- [x] Confirm the renewal timer (`systemctl list-timers | grep certbot`) is active
- [x] Confirm HTTPS vhosts serve 200 and HTTP redirects to HTTPS
- [x] Support `--renew-dry-run [<domain>]` as a quick protocol command — with a domain it scopes the dry-run to that certificate, without one it checks all lineages; exposed as a per-domain button in the panel's Domains table alongside Smoke test
- [x] Managed default server (`templates/nginx-default-reject.conf.tpl`, installed by `setup.sh`): unmatched Hosts fail closed on :80 (`return 444`) and :443 (`ssl_reject_handshake`) so a domain without TLS can never fall through to another domain's HTTPS vhost

---

## Phase 5 — Verification

- [x] `tests/smoke.sh` — for each domain: *(written and run on the VPS, 0 failures)*
  - [x] HTTPS (443) returns 200
  - [x] Response contains that domain's marker content (proves vhost routing, not the default site)
  - [x] PHP executes (not served as plain text)
  - [x] DB connectivity from PHP (small probe script per domain)
  - [ ] Optional: security headers present
- [x] Idempotency: `setup.sh` is safe to re-run; a second `add-domain.sh` is now **rejected** by the `add-domain` preflight profile (duplicate domain = hard fail), leaving vhosts/users/DBs untouched — verified by `tests/preflight-duplicate-test.sh` and the manual test's duplicate step
- [x] Preflight failure drill: unsupported OS (CachyOS) and panel present (Hestia) both verified to fail before any change; non-nginx port-occupied path implemented but not simulated
- [x] Failure injection: break an unrelated nginx config → `add-domain.sh` fails at `nginx -t` (exit 1) and the live site stays 200; also verified TLS-enabled vhosts are preserved on rerun
- [ ] Full reset-from-snapshot → run → smoke cycle, repeated, to prove the whole flow is reproducible

> Note on reset-from-snapshot: this is a **manual, client-side procedure**. The client reinstalls/restores a clean Ubuntu 24.04 snapshot at their provider before each full-cycle run, then runs the full flow and smoke checks. This project has no provider API access, so the automated suite covers everything except the reset itself. The checkbox stays open until the repeated clean-slate cycle is performed and reported by the client. Removing it does not affect project functionality: one VPS with multiple domains, automated LEMP (later LAMP), certbot TLS, per-domain isolation and idempotency are all independent of this test.

---

## Phase 6 — Removal & docs

- [x] `scripts/remove-domain.sh <domain>`: disable vhost (`sites-enabled` → remove), remove docroot/logs, drop MariaDB DB/user, reload nginx behind config test; require explicit confirmation
- [x] README quick protocols (see below) and prerequisites: fresh VPS, sudo/SSH access, DNS A/AAAA records, ports 22/80/443
- [x] How to add a domain, how to remove a domain, rollback notes (snapshot before changes; `nginx -t` gating; restore from snapshot on failure)
- [x] Let's Encrypt rate-limit caveat and staging-endpoint usage
- [x] Note the path to LAMP: only the package list and vhost template are stack-coupled; the domain pattern (docroot/logs/DB/user) is shared

---

## Phase 7 — WordPress app provisioning (shared template)

- [x] `scripts/prepare-wordpress.sh` — download WordPress once into `/var/lib/wsa/wordpress/` (root-owned, dirs 0755 / files 0644), record version + sha256, `--update` refreshes; no-op if already present
- [x] `templates/wp-config.php.tpl` — placeholders for DB name/user/password/table-prefix + salts
- [x] `scripts/add-domain.sh` accepts `--app wordpress|static` (default `static`, preserving Phase 3 behaviour)
- [x] With `--app wordpress`: copy shared template into docroot, render `wp-config.php` from the domain's DB/user/password, generate per-domain salts + unique table prefix, `chown www-data`
- [x] vhost + DB/user + `nginx -t` gate continue exactly as in Phase 3
- [x] `config/domains.conf` accepts optional `domain|app` second field (plain `domain` still valid)
- [x] each action stays a standalone module — no central orchestrator; the step-by-step protocol chains them manually
- [x] `tests/smoke.sh` becomes app-aware: detect `wp-config.php`; for WordPress check `wp-login.php` 200 + WordPress signature, DB via `wp db check` if wp-cli exists (else WARN); static sites keep marker checks
- [x] Idempotency: skip if WordPress already present; never overwrite existing site content

---

## Phase 8 — Web admin panel (`scripts/panel/`)

- [x] `scripts/panel/index.php` — dashboard: stack state, per-domain list (docroot, cert status, logs), cert expiry per domain; shows app type (static / WordPress) and WP version where available
- [x] `scripts/panel/actions.php` — action endpoints: add domain, TLS per domain, renew, smoke, remove domain, **Fetch WordPress package** (calls `prepare-wordpress.sh` only — a site is deployed with Add domain, App = wordpress); each calls the existing script through `sudo`, inheriting preflight + idempotency; allow choosing app type (static / wordpress) when adding a domain. Shared session/CSRF/sudo helpers live in `scripts/panel/bootstrap.php`.
- [x] `scripts/status.sh` — machine-readable state dump: stack state, domains with app type + WP version, cert expiry (via `certbot certificates` or openssl), latest log lines; used by the panel
- [x] `config/panel.conf.example` — panel options (admin path, port, basic-auth, optional WordPress template path default `/var/lib/wsa/wordpress`); real `panel.conf` is gitignored
- [x] Security: passwordless sudo limited to the specific script paths **and granted only to the dedicated `wsa-panel` account** (never `www-data`); Basic Auth on the admin path; CSRF token on POST actions; privileged actions run only through the sudo-limited scripts
- [ ] Optional IP allowlist for the panel listener (documented as optional; Basic Auth + rate limit + fail2ban are active)
- [ ] README quick protocols — document the panel URL and how to log in; note the admin path and the Fetch WordPress package action

---

## Quick protocols

Every command below is executed **on the VPS**. Copy the repo onto the VPS first, then run them in its terminal; do not run this toolchain from a laptop/desktop.

```bash
# 0. Check requirements first (OS, package manager, control panel, conflicts)
bash scripts/preflight.sh

# 1. Fresh VPS: install base + LEMP
bash scripts/setup.sh

# 2. Add and secure a domain
bash scripts/add-domain.sh example.com
LE_STAGING=1 bash scripts/tls.sh example.com   # first pass: staging
bash scripts/tls.sh example.com                # then production

# 3. Verify everything
bash tests/smoke.sh

# 4. Renewal check
bash scripts/tls.sh --renew-dry-run

# 5. Remove a domain
bash scripts/remove-domain.sh example.com
```

---

## Action modules (no central orchestrator)

There is deliberately **no** one-command installer. Every action is an independent module with its own preflight gate and idempotency guard, chained manually through the Quick protocols above:

| Module | Action |
| --- | --- |
| `scripts/preflight.sh` | read-only requirement checks |
| `scripts/setup.sh` | base + LEMP (one-time) |
| `scripts/prepare-wordpress.sh` | shared WordPress template (one-time) |
| `scripts/add-domain.sh` | vhost + docroot + DB/user + app content |
| `scripts/tls.sh` | staging → production cert, renewal check |
| `scripts/remove-domain.sh` | full domain teardown behind confirmation |
| `scripts/status.sh` | domain inventory (human / JSON) |
| `tests/smoke.sh` | end-to-end verification |
| `scripts/panel/*`, `setup-panel.sh`, `uninstall-panel.sh` | optional web UI |

Benefits: each step can be run alone, failures are isolated, and adding an action never changes the others. The cost is that multi-domain setup requires running the domain modules per domain (or via `config/domains.conf` batch mode in `add-domain.sh`).

---

## Key risks / notes

- **Let's Encrypt rate limits** — develop against the staging endpoint; production only for final verification.
- **Secrets** — `.env` with mode 600, gitignored; never commit credentials. It lives at `<repo_dir>/.env` (root of whichever checkout the scripts run from) — not at a fixed path. Since it is untracked, copy it into a new checkout before replacing an old one.
- **Control panels** — hard fail in preflight; they own web config and conflict with generated vhosts.
- **Forgotten DNS** — the most common "script failure" is DNS not pointing at the VPS; preflight checks `dig` before every TLS step.
- **Snapshot/reset procedure** — depends on the VPS provider; document the exact steps once known.
- **PHP-FPM isolation** — per-user pools with sockets owned by the nginx worker group, and a dedicated `wsa-panel` account for the panel. `www-data` has no sudo and cannot connect to tenant sockets. A separate systemd service for the panel FPM master and per-pool `open_basedir` remain follow-ups.
- **Shared WordPress template** — updating the shared template affects only **new** domains; existing sites update via wp-admin / wp-cli.
- **Execution context** — every action module runs on the VPS itself. No client-side SSH wrapper or remote-install path is planned. Running the scripts on the dev machine (e.g. CachyOS) will correctly fail preflight at the OS / package-manager checks.

---

## Target repo layout

```
webserver-archi-automation/
├── PLAN.md                     # this file
├── README.md                   # quick protocols + prerequisites
├── .gitignore                  # .env, *.retry, local secrets
├── lib/
│   ├── common.sh               # shared idempotent helpers
│   └── preflight.sh            # OS/package manager/panel/network checks
├── config/
│   ├── domains.conf            # optional domain list (domain or domain|app)
│   ├── .env.example            # DB credentials template
│   ├── panel.conf.example      # admin panel options (path, port, auth, WP template)
│   └── sudoers-panel.conf.example  # sudoers drop-in limited to panel-called scripts
├── scripts/
│   ├── preflight.sh            # "check requirements first" command
│   ├── setup.sh                # base + LEMP
│   ├── add-domain.sh           # vhost + DB + marker (--app wordpress|static)
│   ├── tls.sh                  # certbot per domain + renewal
│   ├── prepare-wordpress.sh    # one-time shared WordPress template download
│   ├── status.sh               # machine-readable state dump (panel, smoke)
│   ├── setup-panel.sh          # install panel vhost, auth, sudoers, UFW, renewal hook
│   ├── uninstall-panel.sh      # remove panel artifacts; keep sites, certs and stack
│   ├── panel/
│   │   ├── bootstrap.php       # config, CSRF, sudo exec helpers
│   │   ├── index.php           # dashboard
│   │   └── actions.php         # action endpoints
│   └── remove-domain.sh
├── templates/
│   ├── nginx-vhost.conf.tpl
│   ├── nginx-panel.conf.tpl    # public panel listener (:8083)
│   └── wp-config.php.tpl       # WordPress config template
└── tests/
    ├── manual-baseline.md      # documented hand-install steps
    └── smoke.sh                # per-domain smoke checks
```
