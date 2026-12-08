{ config, lib, pkgs, ... }:

# Nextcloud from nixpkgs' module, with PostgreSQL, Redis, PHP-FPM, nginx,
# background cron jobs and the user_oidc app.
#
# State layout:
#   /pool/nextcloud/data         user files (DATA_DIR path variable)
#   /pool/nextcloud/config       config.php (instanceid, passwordsalt, secret)
#   /var/lib/nextcloud/store-apps  apps installed from the Nextcloud App Store
#   /var/backup/postgresql       PostgreSQL dump for backups

let
  port = 8080;
  dataDir = "/pool/nextcloud";
  homeDir = "/var/lib/nextcloud";
  php = config.services.nextcloud.phpPackage;
  occ = "${config.services.nextcloud.occ}/bin/nextcloud-occ";

  # Writes z-homelab.config.php (sorted after NixOS's override.config.php)
  # with the host's domain and gateway from /run/secrets. Runs as root before
  # nextcloud-setup and before phpfpm-nextcloud.
  writeRuntimeConfig = pkgs.writeShellScript "nextcloud-homelab-config" ''
    set -eu
    value() { if [ -s "/run/secrets/$1" ]; then cat "/run/secrets/$1"; fi; }
    domain=$(value HOMELAB_DOMAIN)
    gateway=$(value HOMELAB_GATEWAY)

    install -d -m 0750 -o nextcloud -g nextcloud ${dataDir}/config
    tmp=${dataDir}/config/z-homelab.config.php.tmp
    ${php}/bin/php -r '
      $domain = $argv[1];
      $gateway = $argv[2];
      $trustedDomains = [];
      if ($domain !== "") {
        $trustedDomains[] = "nextcloud." . $domain;
      }
      if ($gateway !== "") {
        $parts = explode(".", $gateway);
        if (count($parts) === 4) {
          $parts[3] = "2";
          $trustedDomains[] = implode(".", $parts);
        }
      }
      $trustedDomains[] = "localhost";
      $trustedDomains[] = "nextcloud";
      $cfg = [
        "trusted_domains" => $trustedDomains,
        "trusted_proxies" => [$gateway !== "" ? $gateway : "10.99.0.0/16"],
      ];
      if ($domain !== "") {
        $cfg["overwrite.cli.url"] = "https://nextcloud." . $domain;
      }
      echo "<?php\n\$CONFIG = " . var_export($cfg, true) . ";\n";
    ' -- "$domain" "$gateway" > "$tmp"
    chown root:nextcloud "$tmp"
    chmod 0640 "$tmp"
    mv "$tmp" ${dataDir}/config/z-homelab.config.php
  '';

  # Runs after nextcloud-setup and before every phpfpm-nextcloud start:
  # refreshes the runtime config, ensures cron mode, creates the initial admin
  # account on first boot, and configures user_oidc when all three OIDC
  # variables are set.
  homelabSetup = pkgs.writeShellScript "nextcloud-homelab-setup" ''
    set -eu
    umask 077
    export USER=root
    value() { if [ -s "/run/secrets/$1" ]; then cat "/run/secrets/$1"; fi; }

    ${writeRuntimeConfig}

    if [ ! -s ${dataDir}/config/config.php ]; then
      echo "nextcloud is not installed yet" >&2
      exit 1
    fi

    # Background jobs run from nextcloud-cron.timer.
    ${occ} background:cron

    # Create an admin account on first boot when no admin exists yet.
    if ! ${occ} group:list --output=json | ${pkgs.jq}/bin/jq -e '(.admin // []) | length > 0' >/dev/null 2>&1; then
      if [ -s /run/secrets/ADMIN_PASSWORD ]; then
        OC_PASS=$(cat /run/secrets/ADMIN_PASSWORD) ${occ} user:add --password-from-env --group=admin admin
      else
        password=$(${pkgs.openssl}/bin/openssl rand -base64 18 | tr -d '\n')
        OC_PASS="$password" ${occ} user:add --password-from-env --group=admin admin
        install -d -m 0750 -o nextcloud -g nextcloud ${homeDir}
        printf '%s\n' "$password" > ${homeDir}/first-admin-password.tmp
        chown root:root ${homeDir}/first-admin-password.tmp
        chmod 0600 ${homeDir}/first-admin-password.tmp
        mv ${homeDir}/first-admin-password.tmp ${homeDir}/first-admin-password
      fi
      # Run initial mimetype migrations while the instance is empty.
      ${occ} maintenance:repair --include-expensive
    fi

    # Sign-in through an OIDC provider when all three variables are set.
    issuer=$(value OIDC_ISSUER_URL)
    client=$(value OIDC_CLIENT_ID)
    if [ -n "$issuer" ] && [ -n "$client" ] && [ -s /run/secrets/OIDC_CLIENT_SECRET ]; then
      issuer="''${issuer%/}"
      case "$issuer" in
        */.well-known/openid-configuration) discovery="$issuer" ;;
        *) discovery="$issuer/.well-known/openid-configuration" ;;
      esac
      run_dir=/run/nextcloud-homelab-setup
      install -d -m 0750 -o root -g nextcloud "$run_dir"
      secret_file="$run_dir/oidc-client-secret"
      trap 'rm -f "$secret_file"' EXIT
      install -m 0400 -o nextcloud -g nextcloud /run/secrets/OIDC_CLIENT_SECRET "$secret_file"
      ${occ} user_oidc:provider OIDC \
        --clientid="$client" \
        --clientsecret-file="$secret_file" \
        --discoveryuri="$discovery" \
        --scope="openid email profile" \
        --unique-uid=0 \
        --resolve-nested-claims=1 \
        --mapping-uid="preferred_username | email | sub" \
        --mapping-display-name="name" \
        --mapping-email="email"
    fi
  '';
in
{
  services.nextcloud = {
    enable = true;
    # Pinned by major version: Nextcloud cannot skip major releases on upgrade.
    package = pkgs.nextcloud35;
    hostName = "nextcloud";
    home = homeDir;
    datadir = dataDir;
    https = true;
    maxUploadSize = "10G";
    fastcgiTimeout = 3600;
    configureRedis = true;
    appstoreEnable = true;
    extraApps = {
      inherit (pkgs.nextcloud35Packages.apps) user_oidc;
    };
    extraAppsEnable = true;

    database.createLocally = true;
    config.dbtype = "pgsql";

    cli.memoryLimit = "512M";
    phpOptions = {
      # The module ties memory_limit to maxUploadSize by default; cap per-worker
      # heap so large uploads do not let PHP exhaust the host's memory.
      memory_limit = lib.mkForce "512M";
      max_execution_time = "3600";
      max_input_time = "3600";
      "opcache.interned_strings_buffer" = "32";
      "opcache.memory_consumption" = "256";
    };
    poolSettings = {
      "pm" = "dynamic";
      "pm.max_children" = "32";
      "pm.start_servers" = "4";
      "pm.min_spare_servers" = "2";
      "pm.max_spare_servers" = "8";
      "pm.max_requests" = "500";
      "pm.status_path" = "/status";
    };
    settings = {
      overwriteprotocol = "https";
      "htaccess.RewriteBase" = "/";
      maintenance_window_start = 1;
      # Needed when an OIDC provider runs behind the same host's Caddy and the
      # domain resolves to a private address. The stack's firewall enforces
      # what the stack may reach.
      allow_local_remote_servers = true;
      user_oidc = {
        enrich_login_id_token_with_userinfo = true;
      };
    };
  };

  # Caddy and the health probe reach nginx on the stack's address.
  services.nginx.virtualHosts.nextcloud = {
    default = true;
    listen = [
      {
        addr = "0.0.0.0";
        inherit port;
      }
    ];
    extraConfig = ''
      client_body_timeout 3600s;
      send_timeout 3600s;
    '';
  };

  # Pinned: a new major version needs a dump and restore.
  services.postgresql.package = pkgs.postgresql_17;

  # A dump next to the database: it restores where a copy of a running
  # Postgres data directory may not. The manifest names the dump unit as the
  # backup's prepare step, so a backup run takes a fresh dump first.
  services.postgresqlBackup = {
    enable = true;
    databases = [ "nextcloud" ];
    location = "/var/backup/postgresql";
    compression = "zstd";
    startAt = "*-*-* 02:30:00";
  };

  # nextcloud-setup uses Redis via override.config.php, so wait for Redis too,
  # and write z-homelab.config.php before installation/upgrade runs.
  systemd.services.nextcloud-setup = {
    after = [ "redis-nextcloud.service" ];
    requires = [ "redis-nextcloud.service" ];
    serviceConfig.ExecStartPre = [ "+${writeRuntimeConfig}" ];
  };

  # Runs before every phpfpm-nextcloud start so setting OIDC variables and
  # restarting phpfpm-nextcloud applies them without restarting the stack.
  systemd.services.nextcloud-homelab-setup = {
    description = "Apply homelab runtime config, initial admin and OIDC settings for Nextcloud";
    after = [
      "nextcloud-setup.service"
      "postgresql.target"
      "redis-nextcloud.service"
    ];
    requires = [
      "postgresql.target"
      "redis-nextcloud.service"
    ];
    before = [ "phpfpm-nextcloud.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = homelabSetup;
    };
  };

  systemd.services.phpfpm-nextcloud = {
    after = [
      "nextcloud-homelab-setup.service"
      "redis-nextcloud.service"
    ];
    requires = [ "nextcloud-homelab-setup.service" ];
    wants = [ "redis-nextcloud.service" ];
  };

  systemd.services.nextcloud-cron = {
    after = [
      "postgresql.target"
      "redis-nextcloud.service"
    ];
  };

  environment.systemPackages = [ pkgs.zstd ];
}
