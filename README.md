# stack-nextcloud

[Nextcloud](https://nextcloud.com), a self-hosted file sync, calendar, contacts
and collaboration server, as a stack for
[homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).

Everything is built from nixpkgs: Nextcloud on PHP-FPM and nginx, PostgreSQL 17,
Redis for distributed caching and file locking, and `nextcloud-cron.timer`
every five minutes for background jobs. The `user_oidc` app is preinstalled and
the Nextcloud App Store stays on so you can install other apps into
`/var/lib/nextcloud/store-apps`.

This first version runs Nextcloud itself. Collabora for document editing and
Talk for calls (including TURN on 3478/udp) are not included yet and come later.

## Getting started

1. Add the stack: `homelab stacks add github:homelab-ngx/stack-nextcloud`, or
   Add stack on the dashboard's Stacks page.
2. Set `DATA_DIR` to the folder that will hold user files and `config.php`.
3. Optionally set `ADMIN_PASSWORD` and the three OIDC variables (see below).
4. Approve the grants and start the stack.
5. Open `https://nextcloud.<your domain>` and sign in as `admin`.

If `ADMIN_PASSWORD` is unset at the first start, the stack creates `admin` with
a random password and writes it to `/var/lib/nextcloud/first-admin-password` in
the stack. On the host, that file is
`/var/lib/homelab/appdata/stacks/nextcloud/root/var/lib/nextcloud/first-admin-password`.
Change the password in Nextcloud and delete that file.

## Large uploads

The route, nginx and PHP each accept bodies up to 10 GB, with a one-hour
FastCGI and PHP request timeout. PHP's per-worker `memory_limit` stays at 512M
so large uploads stream to disk instead of exhausting host memory. Nextcloud's
web, desktop and mobile clients split larger files into chunks automatically.

## Sign in through your OIDC provider

Any provider that serves `/.well-known/openid-configuration` works. The stack
preinstalls Nextcloud's `user_oidc` app and enables userinfo enrichment so
claims absent from the ID token are read from the provider's userinfo endpoint.

1. In your provider, add a confidential client with a client secret and the
   redirect URL `https://nextcloud.<your domain>/apps/user_oidc/code`.
2. Set `OIDC_ISSUER_URL` to the issuer URL from its discovery document, such as
   `https://auth.example.com`.
3. Set `OIDC_CLIENT_ID` and `OIDC_CLIENT_SECRET` on the stack's page, or with
   `homelab stacks var set nextcloud <NAME> --value-stdin`.
4. Restart `phpfpm-nextcloud.service` on the stack's page, or run
   `homelab services restart nextcloud-phpfpm-nextcloud`.

Pass `--secret` when setting `OIDC_CLIENT_SECRET` from the CLI. All three
variables must be set, or Nextcloud keeps whatever OIDC settings it already
had. You can also manage providers in Nextcloud under Administration settings,
OpenID Connect.

Nextcloud asks for the scopes `openid email profile`. It takes the user ID from
`preferred_username` (falling back to `email`, then `sub`), the display name
from `name`, and the address from `email`.

Every account your provider lets through gets a Nextcloud user on first
sign-in, so limit who may use the client in your provider. An existing
Nextcloud user with the same user name is signed in as that user, `admin`
included. New OIDC accounts are regular users until you add one to the `admin`
group with `nextcloud-occ group:adduser admin <user>`.

A provider served by the same host, or on the internet, needs no grant. One
elsewhere on your network needs an egress grant:
`homelab stacks egress add nextcloud <address> 443/tcp`.

## Backup and restore

The stack recommends three folders: `/var/backup/postgresql` (a zstd dump made
by `postgresqlBackup-nextcloud.service`), `DATA_DIR` (user files and
`config/config.php`), and `/var/lib/nextcloud/store-apps` (apps installed from
the App Store). Keep `config/config.php` with the database dump: it holds the
`instanceid`, `passwordsalt` and `secret` that decrypt stored app credentials
and verify passwords.

To restore:

1. Stop `phpfpm-nextcloud.service` and `nginx.service` on the stack's page.
2. Restore the three folders from your backup.
3. Replace the `nextcloud` database from the dump in `/var/backup/postgresql`.
4. Start the services again.

To replace the database from the host, run:

```bash
systemd-run -M nextcloud --wait --pipe -- /bin/sh -c \
  'runuser -u postgres -- dropdb --if-exists nextcloud && \
   runuser -u postgres -- createdb -O nextcloud nextcloud && \
   zstdcat /var/backup/postgresql/nextcloud.sql.zst | runuser -u postgres -- psql -v ON_ERROR_STOP=1 nextcloud'
```

<!-- manifest:start -->
<!-- Made from homelab-stack.json. Change the manifest, not these lines. -->

Nextcloud self-hosted file sync, calendar, contacts and collaboration server.

## Services

- [Nextcloud](https://nextcloud.com) (`phpfpm-nextcloud.service`): A safe home for all your data: file sync, calendars, contacts and sharing.
- [nginx](https://nginx.org) (`nginx.service`)
- [PostgreSQL](https://www.postgresql.org) (`postgresql.service`)
- [Redis](https://redis.io) (`redis-nextcloud.service`)

## Grants

You approve each of these before the stack starts.

- Route: `nextcloud.<your domain>` to port 8080 in the stack, with requests up to 10GB.
- Storage: the folder in `DATA_DIR`, at `/pool/nextcloud` in the stack, read-write.

## Variables

| Name | Kind | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `DATA_DIR` | path | yes |  | Nextcloud's data folder: user files and config.php. The stack's nextcloud user and group take its owner and group. |
| `ADMIN_PASSWORD` | secret | no |  | Password for the initial admin account. Unset, the stack makes a random one at the first start and writes it to /var/lib/nextcloud/first-admin-password. |
| `OIDC_ISSUER_URL` | env | no |  | Your OIDC provider's issuer URL, such as https://auth.example.com. Set it with the two below to sign in through the provider. |
| `OIDC_CLIENT_ID` | env | no |  | The client ID the provider gave Nextcloud. |
| `OIDC_CLIENT_SECRET` | secret | no |  | The client secret the provider gave Nextcloud. |

## Backup

The stack recommends these folders. None is backed up until you add it to a backup.

- Database dump: `/var/backup/postgresql` in the stack.
- Nextcloud data: the folder in `DATA_DIR`.
  - Without `/data/appdata_*/preview/**`. Generated previews. Nextcloud makes them again.
  - Without `/data/appdata_*/css/**`. Compiled stylesheet cache. Nextcloud makes it again.
  - Without `/data/appdata_*/js/**`. Compiled script cache. Nextcloud makes it again.
  - Without `/data/*/uploads/**`. In-progress chunked uploads.
  - Without `/data/nextcloud.log*`. Log files.
- Installed apps: `/var/lib/nextcloud/store-apps` in the stack.

A backup run starts `postgresqlBackup-nextcloud.service` in the stack and waits for it before it copies.

## Health

An update is kept when all of this holds, and rolled back when it does not.

- `phpfpm-nextcloud.service` is active.
- `nginx.service` is active.
- `postgresql.service` is active.
- `redis-nextcloud.service` is active.
- Port 8080 answers at `/status.php`.

Manifest version 1.1, built with nixpkgs `nixos-unstable`. Runs on [homelab-ngx](https://github.com/homelab-ngx/homelab-ngx).

<!-- manifest:end -->

## License

MIT, see [LICENSE](LICENSE).
