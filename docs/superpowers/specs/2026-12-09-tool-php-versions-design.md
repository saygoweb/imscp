# Tool PHP versions: run panel tools on their own PHP, apart from the panel's

Date: 2026-12-09
Status: approved in conversation (sections 1–5), written for review

## Goal

The panel runs on PHP 7.4. The tools installed beside it (phpMyAdmin, Roundcube,
RainLoop, MonstaFTP, and later net2ftp) are tied to that version, and should not
be. Each tool package declares the PHP version it needs and runs in its own
PHP-FPM pool on that version, so a tool can move to PHP 8.x while the panel stays
on 7.4, and the panel can move without dragging every tool with it.

Versions are fixed by the tool package, not chosen by the administrator.

## Today

Two things tie every tool to the panel's PHP.

1. **Runtime.** Each tool's nginx location ends in `include imscp_fastcgi.conf;`,
   which passes to the `imscp_php` upstream, `/run/imscp/imscp_panel.sock`. That
   socket is served by `imscp_panel`, a copy of `php-fpm7.4`
   (`PHP_FPM_BIN_PATH` in `configs/debian/default/frontend/frontend.data.dist`),
   with the panel's `php.ini`, user, `open_basedir` and session directory.
2. **Install.** Every tool is a Composer dependency of `gui/composer.json`, which
   requires `"php": ">=7.4 <8.0"`. A wrapper package that itself requires a PHP
   version is resolved against 7.4.

No tool shares PHP code or sessions with the panel: the panel only links to
them.

Related prior art: the `SGW_PhpVersion` plugin (`saygoweb/imscp-php-version`)
already runs extra PHP-FPM masters per version ("pools") for customer vhosts.
Its layout and unit derivation are reused here. Its operational findings carry
over too: one master's opcache shared memory fills when many unrelated pools
share it, and on PHP 7.4 and 8.0 `opcache.file_cache` makes workers segfault
once that shared memory is full.

## Design

### 1. Core module `iMSCP::PhpFpm::Instance`

One extra PHP-FPM master for one PHP version. Knows nothing about tools,
customers or nginx.

**Identity.** `(version, name)`, e.g. `('8.5', 'imscp_tools')`. Derived:

| What | Where |
|---|---|
| configuration dir | `/etc/php/8.5-imscp_tools/fpm/` — `php.ini`, `php-fpm.conf`, `pool.d/` |
| systemd unit | `/etc/systemd/system/php8.5-fpm-imscp_tools.service` |
| service name | `php8.5-fpm-imscp_tools` |

The `/etc/php/<version>-<name>` directory is a sibling of the distribution's
`/etc/php/<version>`. `Servers::php::preinstall` stops and masks only
directories matching `^[0-9.]+$`, so it never touches an instance.

**Interface.** Methods die on error.

- `new( version => '8.5', name => 'imscp_tools', %roots )` — `%roots` optionally
  overrides `/etc/php`, `/etc/systemd/system`, the list of distribution unit
  directories, so tests can run unprivileged in a temporary directory.
- `ensure( php_ini => $tpl, fpm_conf => $tpl, vars => \%vars, rewrite => 0|1 )`
  - creates the directory tree, renders `php.ini` and `php-fpm.conf` from the
    given templates with `vars` (i-MSCP `process()` placeholders);
  - derives the unit from the distribution's `php<version>-fpm.service`: drops
    any line mentioning `php-fpm-socket-helper`, appends ` (<name>)` to
    `Description=`, rewrites `ExecStart`'s `--fpm-config <path>` to the
    instance's `php-fpm.conf` and appends `-c <instance fpm dir>`; dies if the
    result has no `ExecStart` naming the instance directory; daemon-reload after
    writing;
  - the distribution unit is looked for in `/etc/systemd/system`,
    `/usr/local/lib/systemd/system`, `/lib/systemd/system`,
    `/usr/lib/systemd/system`, in that order, and only a regular file counts (a
    masked unit is a symlink to `/dev/null`);
  - `rewrite => 0` writes each file only if absent (hand-tuning kept);
    `rewrite => 1` rewrites every file every call.
- `setPool( $name, $content )`, `removePool( $name )`, `pools()` — manage
  `pool.d/<name>.conf`.
- `start()`, `stop()`, `restart()`, `reload()`, `enable()` (unmasks first),
  `disable()`, `isRunning()` — through `iMSCP::Service`.
- `remove()` — stop, disable, delete the unit and the configuration directory,
  daemon-reload.

Rules: systemd only (clear error otherwise). Extensions are not duplicated: an
instance loads what `phpenmod -v <version>` enabled for its version. The module
never writes to `/etc/php/<version>` or to the stock `php<version>-fpm` service.

Not in this work: moving the plugin onto this module. The interface is shaped so
the plugin's `_ensurePool`, `_ensureUnit` and `_syncPhpConf` can later become
`ensure( rewrite => 0 )`.

### 2. Tools on the module: `Package::FrontEnd::ToolsPhp`

**One instance per PHP version, shared by all tools on it,** named
`imscp_tools` (an underscore: the plugin's pool keys are `[a-z0-9-]`, so it can
never collide with an administrator's pool). **One pool per tool,** socket
`/run/imscp/tools/<tool>.sock`.

**A tool declares its PHP in its `Handler.pm`:**

```perl
sub phpRequirements { { version => '8.4', php_values => { memory_limit => '256M' }, php_admin_values => {} } }
```

and in its `install()` calls
`Package::FrontEnd::ToolsPhp->getInstance()->addTool( $name, $self->phpRequirements() )`,
then renders its `nginx.conf` with `{PHP_FASTCGI_PASS}` =
`unix:/run/imscp/tools/<name>.sock` (`ToolsPhp->socketFor( $name )`).
The wrapper package's `composer.json` drops its `"php"` requirement.

**The coordinator** registers on `afterSetupInstallPackages` (every package's
`install()` has run, no `postinstall()` yet), and then:

1. for each declared version, `ensure( rewrite => 1 )` the `imscp_tools` instance
   and writes one pool per tool on it;
2. removes the pool file of any tool not declared this run, on any
   `imscp_tools` instance; `remove()`s any `imscp_tools` instance left with no
   pools;
3. empties each declared tool's opcache file-cache directory;
4. enables and restarts each remaining instance, and records the installed
   `php<version>-fpm` package version in the instance directory
   (`.imscp-php-package-version`).

Setup runs every selected package, so the set declared in one run is complete.
FrontEnd's existing nginx reload in its post-install picks up the tool
locations.

**Instance files.** `php.ini` from the panel's template
(`configs/debian/default/frontend/php.ini`), with
`opcache.memory_consumption = 128` and `opcache.max_accelerated_files = 20000`
(the panel's 64 / 7000 are sized for the panel alone), and
`opcache.validate_timestamps = 1` with `opcache.revalidate_freq = 60` (the
panel never revalidates, so a file cache would never see an edited file).
`php-fpm.conf`: a new
template `configs/debian/default/frontend/tools-php-fpm.conf` — `[global]` with
`pid = /run/imscp/tools/php<version>-fpm.pid`,
`error_log = syslog` (ident `php<version>-fpm-imscp_tools`; nothing to rotate), and
`include = <instance fpm dir>/pool.d/*.conf`.

**Pool file** from a new template
`configs/debian/default/frontend/tools-pool.conf`, based on the panel's pool:

- `user`/`group` = the front-end user/group; `listen.owner`/`listen.group`/
  `listen.mode` as `imscp_panel.sock` (so nginx can connect);
- `pm = ondemand`, `pm.max_children = {FRONTEND_FCGI_CHILDREN}`,
  `pm.process_idle_timeout = 60s`, `pm.max_requests = {FRONTEND_FCGI_MAX_REQUEST}`;
- `open_basedir`, `upload_tmp_dir`, `date.timezone`, `sendmail_path`, upload
  limits, `env[TMPDIR]` — the panel's values;
- `session.save_path = {WEB_DIR}/data/sessions/<tool>` (created `0700`, front-end
  user), so the panel's session GC and a tool's don't delete each other's
  sessions;
- the tool's `php_values` last, as `php_value[...]`, and its optional
  `php_admin_values` as `php_admin_value[...]`. Refused in either, naming the
  tool: `user`, `group`,
  `listen*`, `open_basedir`, `opcache.file_cache`.

**Opcache.**

- Shared memory on in every instance (from the template).
- File cache on 8.1 and later:
  `php_admin_value[opcache.file_cache] = /var/cache/php-opcache/imscp_tools/<tool>`,
  directory `0700` owned by the front-end user, under the root the plugin uses.
- Never on 7.4 or 8.0 — enforced by the coordinator, whatever a tool asks.
- The template sets `opcache.validate_timestamps = 0`, which the file cache
  honours too, so step 3 above empties a tool's file cache on every setup run
  (a tool only changes through setup); restart clears shared memory.
- No prune job: tool code only changes through setup, which empties the cache.

**nginx.** `imscp_fastcgi.conf` is split: a new `imscp_fastcgi_params.conf`
holds every `fastcgi_param`, `fastcgi_index`, `fastcgi_intercept_errors` and
`fastcgi_read_timeout`; `imscp_fastcgi.conf` becomes
`include imscp_fastcgi_params.conf;` + `fastcgi_pass imscp_php;`. The panel
is unchanged. A tool's location:

```nginx
location ~ \.php$ {
    include imscp_fastcgi_params.conf;
    fastcgi_pass {PHP_FASTCGI_PASS};
}
```

### 3. The tools

| Tool | Version | PHP it supports | Instance |
|---|---|---|---|
| phpMyAdmin | 5.2.3 | 7.2–8.x | **8.4** |
| Roundcube | 1.3.15 (`saygoweb/roundcube`) | 5.4–7.x | **7.4** |
| RainLoop | `saygoweb/rainloop` | 7.x | **7.4** |
| MonstaFTP | 1.8.8 (`saygoweb/Monsta-FTP`) | 5.x/7.x | **7.4** |

All four leave the panel's pool; afterwards `imscp_panel.sock` serves only the
panel. Moving Roundcube/RainLoop to PHP 8 needs an application upgrade, which is
separate work and becomes a one-line version change.

Roundcube's and RainLoop's Handler and `nginx.conf` live in the
`saygoweb/roundcube` and `saygoweb/rainloop` forks: each gets a commit for
`phpRequirements`, `addTool` and `{PHP_FASTCGI_PASS}`, with its `"php"`
requirement removed. Setup resolves these forks at install time (Roundcube
from the `1.3.x-sgw` branch, RainLoop from `^1.0` tags), so the fork commits
go on new branches — `1.3.x-sgw-tools-php` and `tools-php` — that installs from
`main` never resolve; `Roundcube.pm` and `RainLoop.pm` move their version
constraints to `dev-1.3.x-sgw-tools-php` and `dev-tools-php`. Tagging them is
a follow-up after merge.
phpMyAdmin and MonstaFTP are in-tree (`gui/composer-packages/`).

Order (each independently releasable):

1. core module, coordinator, `imscp_fastcgi.conf` split — nothing uses them;
2. phpMyAdmin (8.4) and MonstaFTP (7.4);
3. Roundcube and RainLoop (fork commits, then reference bumps here).

net2ftp (8.5) is **out of scope**: it gets its own spec (its SSRF guard vs the
local FTP server, public-site defaults, optional MySQL log, admin panel,
protocols).

### 4. Lifecycle and failures

**Setup / reconfigure.** Self-correcting each run, as in §2. Installs that
predate this build the instances, then (same run) the tool nginx files point at
them; nginx is reloaded after both. Old tool sessions in `data/sessions/` are
left for the panel's GC (users log in to tools once more).

**Runtime directory.** A `d /run/imscp/tools 0755 root root` line is added to
the existing `/etc/tmpfiles.d/imscp_panel.conf` (which already creates
`/run/imscp`), so it exists at boot; the coordinator also creates it during
setup.

**PHP package upgrades.** apt restarts only the stock `php<version>-fpm`.
FrontEnd's `dpkgPostInvokeTasks` also calls `ToolsPhp->dpkgPostInvokeTasks()`,
which compares each `imscp_tools` instance's recorded package version with the
installed `php<version>-fpm` (`dpkg-query -W -f '${Version}'`); on a difference
it empties that instance's tools' file caches, restarts it and records the new
version.

**Failures.**

- Tool declares a version that is not installed (no `php-fpm<version>` binary or
  no distribution unit): setup fails naming tool and version.
- Distribution unit missing, or without an `ExecStart` naming `--fpm-config`:
  setup fails with the unit path.
- Instance fails to start: setup fails naming the service. The panel's pool is
  a separate master and keeps working.
- Not systemd: setup fails with a clear message.

**Uninstall.** A tool deselected in the dialog: its pool is removed on the next
run, its instance too if it was the last pool. i-MSCP uninstalled
(`FrontEnd::uninstall`): every `imscp_tools` instance is removed, with
`/run/imscp/tools` and the tools' file caches (the tmpfiles file goes with the
panel's, as today). Nothing in `/etc/php/<version>` and no
plugin pool is touched.

### 5. Testing

Tests under `test/perl/`, run with
`prove -Iengine/PerlLib -Iengine/PerlVendor test/perl`.

- `test/perl/iMSCP-PhpFpm-Instance.t` — unprivileged, roots in a temp dir,
  `iMSCP::Service` replaced by a recorder:
  - paths, service name from `(version, name)`;
  - unit derived from a fixture `php8.5-fpm.service`: socket-helper lines gone,
    `ExecStart` has the instance's `--fpm-config` and `-c`, `Description`
    names the instance, daemon-reload requested;
  - masked distribution unit (symlink to `/dev/null`) skipped for the real file;
    none at all dies clearly;
  - `rewrite => 0` keeps hand-edited files, `rewrite => 1` replaces them;
  - `setPool` / `removePool` / `pools()`; `remove()` deletes unit and directory
    and nothing else.
- `test/perl/Package-FrontEnd-ToolsPhp.t` — the module mocked:
  - pool rendering (panel values, per-tool session dir, tool `php_values`);
  - forbidden keys refused naming the tool;
  - file-cache line present on ≥ 8.1, absent on 7.4/8.0 even if requested;
  - undeclared pools and empty instances removed;
  - version not installed fails naming the tool;
  - dpkg check restarts (and empties caches) only on a package version change.
- `test/tools-php-check.sh`, run as root inside an installed i-MSCP (the CI
  image installs no tools — its preseed sets every tool package to `No` — so it
  runs on a dev stack installed with all four tools): `php8.4-fpm-imscp_tools`
  and `php7.4-fpm-imscp_tools` active; each installed tool's socket served by
  the right binary (`/proc/<pid>/exe`); each installed tool's URL answers
  through nginx without 502; `imscp_panel.sock` has only the panel pool. A
  second `imscp-reconfigure` changes nothing; `test/panel-sweep.sh` still
  passes. The CI smoke test additionally checks that no `imscp_tools` instance
  exists when no tool is installed.
- Manual on a dev stack: real use of each tool from the panel; `apt install
  --reinstall php8.4-fpm` and confirm the phpMyAdmin instance was restarted.
