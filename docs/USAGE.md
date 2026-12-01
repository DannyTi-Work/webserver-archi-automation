# Using the toolchain

Every command runs **on the VPS** as root, from the repo directory.

## Mental model

```text
<repo_dir>/                 repo checkout (scripts you run) — any directory you clone/copy it to
/home/<user>/<domain>/public_html   owned site docroot (legacy: /var/www/<domain>)
/etc/nginx/conf.d/          per-domain vhost
/var/log/nginx/<domain>.*   per-domain logs
/var/lib/wsa/wordpress/     shared WordPress template (read-only)
<repo_dir>/.env             per-domain DB passwords (0600, gitignored)
/etc/letsencrypt/           certificates (NOT removed by remove-domain.sh)
```

The stack (nginx, MariaDB, PHP-FPM, UFW, chrony, certbot) is installed **once**.
Domains are added and removed on top of it.

> **`.env` follows the repo.** Each script resolves its own directory and writes
> secrets to `<repo_dir>/.env` — the root of whichever checkout you run it from.
> A git clone at `/root/webserver-archi-automation` uses
> `/root/webserver-archi-automation/.env`; a manually created copy such as
> `/root/wsa` uses `/root/wsa/.env`. Both behave identically. `.env` is gitignored,
> so it is **not** carried by `git pull` — back it up before replacing a checkout.

## Command reference

| What you want | Command |
| --- | --- |
| Check the machine is suitable | `bash scripts/preflight.sh` |
| Install base + LEMP | `bash scripts/setup.sh` |
| Add a static site | `bash scripts/add-domain.sh example.com` |
| Add a WordPress site | `bash scripts/add-domain.sh blog.example.com --app wordpress` |
| Download / refresh the WP template | `bash scripts/prepare-wordpress.sh [--update]` |
| Enable HTTPS | `bash scripts/tls.sh example.com` |
| Test HTTPS on staging first | `LE_STAGING=1 bash scripts/tls.sh example.com` |
| Check renewal works | `bash scripts/tls.sh --renew-dry-run [example.com]` (no domain = all certificates) |
| List managed databases | `bash scripts/databases.sh --json` |
| Create a standalone DB | `bash scripts/databases.sh create blogdb` |
| Attach an empty DB to WordPress | `bash scripts/databases.sh attach blogdb blog.example.com` |
| Delete a managed DB | `bash scripts/databases.sh delete blogdb --yes` |
| Verify a site | `bash tests/smoke.sh example.com` |
| Remove a site | `bash scripts/remove-domain.sh example.com` |
| Inspect all domains (JSON) | `bash scripts/status.sh --json` |

## Before you start

1. **DNS first.** `example.com` must resolve to the VPS IP *before* `add-domain.sh`;
   preflight compares `dig` against the VPS public IP and hard-fails otherwise.
   `www.example.com` is optional and is included in the certificate only when it resolves.
2. **Root.** All mutating scripts need root or passwordless sudo.
3. **Ports 22/80/443** open at the cloud provider (UFW is handled by `setup.sh`).

## First install (modules, in order)

Every action is an independent module — run them one at a time, from `<repo_dir>`
(e.g. `/root/webserver-archi-automation`, any clone location):

```bash
cd <repo_dir>
bash scripts/preflight.sh                       # read-only, expect 0 failures
bash scripts/setup.sh                           # install / verify LEMP (once)
bash scripts/add-domain.sh example.com          # vhost + DB + user + marker
LE_STAGING=1 bash scripts/tls.sh example.com    # staging certificate first
bash scripts/tls.sh example.com                 # then production
bash tests/smoke.sh example.com                 # verify complete
```

There is no single "install everything" command by design — each module has its own
preflight gate and idempotency guard, so failures stay isolated and actions can be
run independently.

## Adding sites

Static (default) — creates a marker page that proves vhost, PHP and DB work:

```bash
bash scripts/add-domain.sh example.com
```

> **Duplicate domains fail.** If a vhost or docroot for the domain already
> exists, preflight's `add-domain` profile rejects it before any change is made.
> For a domain that already exists, use `tls.sh` for certificates or
> `remove-domain.sh` for teardown — a second `add-domain.sh` will not update it.

WordPress — copies the shared template and generates `wp-config.php` with that
domain's credentials, unique salts and table prefix:

```bash
bash scripts/prepare-wordpress.sh                 # once; --update to refresh
bash scripts/add-domain.sh blog.example.com --app wordpress
```

Finish the install at `https://blog.example.com/wp-admin/install.php`.

Batch mode — edit `config/domains.conf`, then run without arguments:

```conf
example.com
blog.example.com|wordpress
```

```bash
bash scripts/add-domain.sh          # provisions every listed domain
bash scripts/preflight.sh add-domain example.com  # check before adding (duplicate = hard fail)
```

## Users (Hestia-style)

```bash
bash scripts/users.sh --json
bash scripts/users.sh create alice --role user        # Linux user + FPM pool
bash scripts/add-domain.sh blog.example.com --owner alice --app wordpress
bash scripts/databases.sh create shop --owner alice   # DB name: alice_shop
bash scripts/users.sh suspend alice                   # pool off + DB accounts locked
bash scripts/users.sh unsuspend alice
bash scripts/users.sh ensure alice                   # repair a missing FPM pool
bash scripts/users.sh delete alice --yes --force
```

A user's domains live at `/home/<user>/<domain>/public_html`, run under that
user's PHP-FPM socket, and their DBs are prefixed with `<user>_`. The home
directory is `0750 <user>:<user>`: nginx never opens tenant files — every request
is handed to the site's `router.php` through a fixed `SCRIPT_FILENAME`, so the
PHP-FPM worker (running as the user) handles PHP *and* static assets. Other
local users cannot enter the directory. Suspension renames the pool config out of nginx/PHP-FPM's view and locks
the user's DB accounts. Existing untagged resources are treated as owner
`admin` with the legacy flat `/var/www/<domain>` layout — no migration is
performed.

### All-PHP routing (why no nginx group is needed)

The vhost has no `root`, `index`, `try_files` or static location. It passes every
request to `router.php` with a fixed `SCRIPT_FILENAME`, so nginx never calls
`stat()` or opens anything under the home — it only connects to the FPM socket.
The router resolves the requested path with `realpath()`, rejects anything that
escapes the docroot, then either includes the PHP file, streams a static file,
or falls back to `index.php` for WordPress permalinks.

Consequences to be aware of:

- **Static assets are served by PHP**, so every CSS/JS/image request consumes an
  FPM worker. Tenant pools use `pm.max_children = 30` to absorb a full page load.
- Each pool has `open_basedir` set to `/home/<user>:/tmp` and a private
  `.sessions` directory; the shared PHP session path is not used.
- Symfony/nginx configs must never reintroduce `try_files $uri ...`, `index`, or
  `location ~* \.(css|js|png)$` — those make nginx stat the home again.
- The upside: an nginx-worker compromise cannot read any user's home directory.
  The isolation boundary is the FPM pool user, which runs tenant code only.

## Database management

Databases are managed independently of domains. Each domain still gets its own
dedicated DB automatically, but you can also create one on its own and connect
it to WordPress later:

```bash
bash scripts/databases.sh create blogdb                    # DB + blogdb_u user
bash scripts/add-domain.sh blog.example.com --app wordpress --db blogdb
# or, for a site that already exists:
bash scripts/databases.sh attach blogdb blog.example.com   # rewrites wp-config.php
bash scripts/databases.sh --json                           # inventory used by the panel
bash scripts/databases.sh delete blogdb --yes              # refuses while attached
```

`remove-domain.sh --keep-db` removes the site but keeps its database as a
managed, unattached one. The panel exposes all of this in its **Databases** tab.

## Web panel login

The panel at `https://<PANEL_DOMAIN>:<PANEL_PORT>/_wsa-admin/` uses **per-user
login**, not a shared Basic Auth password. Enter the username and password of a
user created with `users.sh create <user>`; the password is checked against that
user's bcrypt hash in `/var/lib/wsa/users/<user>.htpasswd`. If you created the
user without `--password`, the generated password is in
`/var/lib/wsa/users/<user>.password` (mode 600, root only).

- **Admin** (`--role admin`) sees all domains, databases and users, and may run
  every action, including user management and the all-certificate renew dry-run.
- **User** (`--role user`) sees and manages only resources whose `OWNER` matches
  its username. New domains and databases are forced to be owned by that user,
  whatever the form sends. The Users tab and user-management actions are hidden
  and rejected.
- Suspending or deleting a user takes effect immediately: the session is
  re-checked against the user's `STATE` on every request, so an existing cookie
  stops working.
- Failed logins are written to the persistent action log. After
  `LOGIN_FAILURE_LIMIT` failures from one IP within `LOGIN_LOCKOUT_SECONDS`,
  further attempts are refused until the window expires.

## phpMyAdmin

Set `PHPMYADMIN_ENABLED="1"` in `config/panel.conf`, then re-run
`bash scripts/setup-panel.sh` — it calls `scripts/setup-phpmyadmin.sh`.
Open `https://<PANEL_DOMAIN>:<PANEL_PORT>/_wsa-admin/phpmyadmin/` while signed
in to the panel.

- **Two independent gates.** nginx `auth_request` requires a live panel session
  for every file under that path (PHP and static); then phpMyAdmin's own cookie
  login requires a managed database user and password. Opening the URL with no
  panel session redirects to `login.php`.
- **Which credentials.** `databases.sh --json` prints each database's user and
  the `.env` key holding its password. MariaDB root is unix_socket-only and is
  deliberately not configured in phpMyAdmin.
- **Imports.** `client_max_body_size` is raised to `PHPMYADMIN_BODY_SIZE`
  (default 16m) for SQL dumps.
- **Rate limit.** phpMyAdmin has its own `wsa_pma` zone (60r/m, burst 60) so its
  many AJAX requests do not hit the panel's stricter 10r/m limit and return 503.
- **Secrets.** The Blowfish secret lives at `/etc/wsa/phpmyadmin-blowfish.key`
  (mode 0600, exactly 32 bytes) and the temp directory at
  `/var/lib/wsa-panel/phpmyadmin/tmp` (mode 0700, owned by the panel account).
  `LoginCookieValidity` is 1440 to match PHP's `session.gc_maxlifetime`. No **user** DB passwords are written
  to phpMyAdmin's config. The one service password it does contain is the
  package-created `phpmyadmin@localhost` control account, read from
  `/etc/dbconfig-common/phpmyadmin.conf`; it overrides stale Hestia-era
  `conf.d/01-localhost.php` settings that pointed at a non-existent `pma` user
  and caused "controluser failed" errors.
- **Removal.** `uninstall-panel.sh` removes the link, config, secret and temp
  dir; add `--purge-phpmyadmin` to also apt-purge the package.
- **Caveat.** phpMyAdmin login failures are application-level and are not seen
  by the fail2ban `nginx-http-auth` jail. Keep apt security updates current.

## Verifying

```bash
bash tests/smoke.sh example.com    # one domain
bash tests/smoke.sh                # all domains from config/domains.conf
```

Manual equivalents:

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://example.com/
curl -sS https://example.com/     # static: <h1> + "PHP OK" + "DB OK"
curl -sSI https://example.com/    # headers
```

## TLS notes

- `LE_STAGING=1` issues an untrusted staging certificate; browsers warn, but it does
  not consume production rate limits. Do staging first.
- The production run detects a staging certificate and replaces it.
- Renewal is automatic (`certbot.timer`). `tls.sh <domain>` only issues/deploys that
  domain's cert and runs a dry-run scoped to that certificate (`--cert-name`).
  `bash scripts/tls.sh --renew-dry-run <domain>` checks one certificate; without a
  domain it checks every certificate on the VPS. The panel's Domains table has a
  per-domain **Renew dry-run** button and a per-domain **Smoke test** button.

## Removing a site

```bash
bash scripts/remove-domain.sh example.com        # asks you to retype the domain
bash scripts/remove-domain.sh example.com --yes  # no prompt
```

Removes the vhost, docroot, per-domain logs, database, DB user and the `.env`
credential, then reloads nginx behind `nginx -t`.

> **Certificates are not removed.** To clean them up too:
> `certbot delete --cert-name example.com --non-interactive`

> **DNS gotcha.** Removal re-runs the `domain` preflight, which includes the DNS
> check. If the A record was already deleted, removal fails — restore DNS
> temporarily or clean up by hand.

> **Partial-removal hazard.** If you delete a domain's certificate with
> `certbot delete` **before** running `remove-domain.sh`, the vhost still
> references the now-missing cert and `nginx -t` fails — which blocks
> `remove-domain.sh` itself. Recovery: strip the broken `listen 443 ssl` block
> from the vhost (so `nginx -t` passes), then re-run `remove-domain.sh`. To avoid
> this, always run `remove-domain.sh` **first**, and only delete the certificate
> afterwards.

## Idempotency

Every script is safe to re-run: installed packages, services, vhosts, databases,
DB users and WordPress content are detected and skipped. The only value that gets
rewritten is `wp-config.php`'s DB password when `.env` and MariaDB drift apart.

## Updating the tool on the VPS

A manually created directory does not track the repo. Keep a clone instead:

```bash
git clone https://github.com/DannyTi-Work/webserver-archi-automation.git
cd webserver-archi-automation
git pull --ff-only
```

Every checkout location works — the scripts use their own path, so `<repo_dir>/.env`
is always the active secret store. If you replace a checkout, copy `.env` into the
new one first (it is gitignored, so `git clone` will not bring it):

```bash
cp /path/to/old-checkout/.env /path/to/new-checkout/.env
chmod 600 /path/to/new-checkout/.env
```

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `[FAIL] DNS ... does not resolve` | A record missing or not propagated |
| `[FAIL] control panel installed` | Hestia / cPanel / etc. present — use a clean VPS |
| `[FAIL] conflicting stack packages` | `apache2` or `mysql-server` installed |
| `502 Bad Gateway` | PHP-FPM down or socket group mismatch (re-run `setup.sh`) |
| `DB FAIL` on the marker page | `.env` password ≠ MariaDB user (re-run `add-domain.sh`) |
| WordPress "Error establishing a database connection" | same as above |
| Browser "Unable to connect" on `https://` | certificate not issued yet — use `http://` or run `tls.sh` |
| certbot "Could not automatically find a matching server block" | `www.` resolves but is missing from `server_name` — re-run `add-domain.sh` |
