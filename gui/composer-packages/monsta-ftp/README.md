# imscp/monsta-ftp (in-tree)

The i-MSCP glue for the MonstaFTP Web-based FTP client, carried in-tree and
wired into `gui/composer.json` as a `path` repository.

## Why this exists

It was published as `imscp/monsta-ftp` from the i-mscp-3rd-party/monsta-ftp
repository, which is gone. Packagist still lists its releases (1.0.0 to 1.0.2),
so Composer resolves them and then fails to download them (HTTP 404), and the
whole install stops in `iMSCP::Composer`.

Those releases bundled MonstaFTP 2.9.1. MonstaFTP 2.x is proprietary: its
licence does not allow redistributing it on its own, and i-MSCP patched out
its Pro licence check to get connection restrictions. It is not carried here.

## What it installs

**MonstaFTP 1.8.8**, the last open source (GPL-3.0) release, from the
[saygoweb/Monsta-FTP](https://github.com/saygoweb/Monsta-FTP) fork of
MonstaApps/Monsta-FTP. It is declared as `saygoweb/monsta-ftp` in a `package`
repository in `gui/composer.json`, pinned to a commit, and lands in
`vendor/saygoweb/monsta-ftp`. The patches under `gui/patches/monsta-ftp/` are
applied to it by cweagans/composer-patches (see the `patches` section of
`gui/composer.json`).

This package is three files, used by `Package::WebFtpClients::MonstaFTP`:

- **`src/Handler.pm`** — the package handler, copied into the engine at
  preinstall: builds MonstaFTP's `config.php`, installs the nginx snippet and
  links `public/tools/monstaftp`.
- **`src/config.php`** — the MonstaFTP configuration template. The FTP host is
  fixed to `127.0.0.1`, so users can only log in to the local FTP server.
- **`src/nginx.conf`** — the `/monstaftp/` location for the panel vhost.

## What changed from 1.0.2

The version is `2.0.0`, so that it sorts above every release Packagist still
advertises.

- MonstaFTP 2.9.1 is replaced by 1.8.8. 1.x has no settings file and no
  connection restrictions; the host, port, passive mode and SSL come from
  `config.php` instead, and 1.x ignores the host the user enters when
  `$ftpHost` is set.
- The URL is still `/monstaftp/`.
- The old `settings.json` options with no 1.x equivalent (`disableMasterLogin`,
  `hideProUpgradeMessages`, `initialDirectory`) are gone, and so is the
  `onLoadTemplate` hook for `settings.json`. The `config.php` hook remains.

## Security patch

MonstaFTP 1.x is archived and unmaintained, and it is served on the control
panel's origin as the panel's system user, so a flaw in it is a flaw in the
panel. `gui/patches/monsta-ftp/001-security-fixes.patch` fixes:

- **Local file include (unauthenticated).** The login stored the posted `lang`
  in the session unchecked, before the FTP login was verified, and later
  requests included `languages/<lang>`. Pointed at the attacker's own session
  file, holding PHP code posted as the user name, that ran code as the panel
  user. The language is now always one of the files in `languages/`.
- **SSRF.** "Fetch file" fetched any URL from the server into the user's FTP
  space (loopback services, the LAN, cloud metadata). It is removed.
- **CSRF.** The referer check matched the server name anywhere in the referer.
  It now compares hosts, and the session cookie is `SameSite=Strict`,
  `HttpOnly`, `Secure` over HTTPS and scoped to `/monstaftp/`.
- **Session fixation.** The session id is regenerated on login, and
  uninitialised session ids are refused (`session.use_strict_mode`).
- **Saved logins.** "Save login" kept the FTP password in a plaintext cookie
  for a year, on the whole panel origin. The option is gone.
- **Escaping.** The FTP user and host and the owner, group and permissions
  columns are HTML-escaped.

Still open: the login lockout lives in the session, so dropping the cookie
resets it, and every attempt reaches the FTP server from 127.0.0.1. Brute force
protection has to come from the FTP server's own limits.
