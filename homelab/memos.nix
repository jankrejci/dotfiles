# Memos note-taking service
#
# - self-hosted notes with markdown support
# - PostgreSQL backend with borg backup
# - Dex SSO authentication
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.memos;
  # Stopped on the standby twin, see homelab/standby.nix.
  active = !config.homelab.standby;
  global = config.homelab.global;
  services = config.homelab.services;
  domain = global.domain;
  memosDomain = "${cfg.subdomain}.${domain}";
in {
  options.homelab.memos = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable Memos note-taking service";
    };

    ip = lib.mkOption {
      type = lib.types.str;
      description = "IP address for nginx to listen on";
    };

    port = lib.mkOption {
      type = lib.types.port;
      description = "Port for memos server";
    };

    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "memos";
      description = "Subdomain for memos";
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      # Register OIDC client with Dex for SSO.
      #
      # The IdP field mapping lives in the memos database, not here, because
      # memos stores IdP config in the idp table rather than reading it from
      # env or a file. Default mapping uses preferred_username as identifier,
      # but Dex returns that claim empty for local staticPasswords users even
      # when username is set. Memos 0.27 rejects empty identifiers, so login
      # fails. Workaround: patch identifier to name in the DB:
      #
      #   UPDATE idp SET config = jsonb_set(config, '{fieldMapping,identifier}',
      #     '"name"') WHERE name = 'Dex';
      #
      # Revisit once the Dex preferred_username issue is fixed upstream.
      #
      # Since memos 0.31 SSO sign-in finds an account only through a row in
      # the user_identity table and no longer by matching the username. An
      # account created before that has no row, so its SSO login is treated
      # as a new registration and refused. The supported fix is to sign in
      # with the local password and link Dex under Settings, My Account,
      # Linked identities. Without a known password, insert the row directly,
      # where provider is the idp uid and extern_uid the Dex username:
      #
      #   INSERT INTO user_identity (user_id, provider, extern_uid)
      #     VALUES (<user id>, '<idp uid>', '<dex username>');
      homelab.dex.clients = [
        {
          id = "memos";
          name = "Memos";
          redirectURIs = ["https://${memosDomain}/auth/callback"];
          secretRekeyFile = ../secrets/dex-memos-secret.age;
        }
      ];

      homelab.activeUnits = ["memos.service"];

      # Register IP for services dummy interface
      homelab.serviceIPs = lib.mkIf active [cfg.ip];
      networking.hosts.${cfg.ip} = [memosDomain];

      # Firewall: allow HTTPS on VPN interface
      networking.firewall.interfaces."${services.netbird.interface}".allowedTCPPorts = [
        services.https.port
      ];

      # Create memos database in PostgreSQL, reuses existing server from immich
      services.postgresql = {
        ensureDatabases = ["memos"];
        ensureUsers = [
          {
            name = "memos";
            ensureDBOwnership = true;
          }
        ];
      };

      # Memos service with PostgreSQL backend
      services.memos = {
        enable = true;
        # Stable 26.05 ships 0.25.3, while the database already carries the
        # schema migrations up to 0.31, so stable would mean a downgrade.
        package = pkgs.unstable.memos;
        settings = {
          MEMOS_ADDR = "127.0.0.1";
          MEMOS_PORT = toString cfg.port;
          MEMOS_DRIVER = "postgres";
          MEMOS_DSN = "postgresql:///memos?host=/run/postgresql";
          # memos requires an explicit data dir, it has no built-in default
          MEMOS_DATA = "/var/lib/memos";
        };
      };

      # Ensure memos starts after PostgreSQL
      systemd.services.memos.after = ["postgresql.service"];
      systemd.services.memos.requires = ["postgresql.service"];

      # Nginx reverse proxy
      services.nginx.virtualHosts.${memosDomain} = {
        listenAddresses = [cfg.ip];
        forceSSL = true;
        useACMEHost = domain;
        locations."/" = {
          proxyPass = "http://127.0.0.1:${toString cfg.port}";
          proxyWebsockets = true;
          recommendedProxySettings = true;
        };
      };
    }

    # Alert and health check
    {
      homelab.dashboardEntries = lib.mkIf active [
        {
          name = "Memos";
          url = "https://${memosDomain}";
          icon = ../assets/dashboard-icons/memos.svg;
        }
      ];

      homelab.alerts.memos = lib.mkIf active [
        {
          alert = "MemosDown";
          expr = ''node_systemd_unit_state{name="memos.service",state="active",host="${config.homelab.host.hostName}"} == 0'';
          labels = {
            severity = "warning";
            host = config.homelab.host.hostName;
            type = "service";
          };
          annotations.summary = "Memos note-taking service is down";
        }
      ];

      homelab.healthChecks = lib.mkIf active [
        {
          name = "Memos";
          script = pkgs.writeShellApplication {
            name = "health-check-memos";
            runtimeInputs = [pkgs.systemd];
            text = ''
              systemctl is-active --quiet memos.service
            '';
          };
          timeout = 10;
        }
      ];
    }

    # Register backup job for borg backup with database dump
    {
      homelab.backup.jobs = [
        {
          name = "memos";
          paths = ["/var/lib/memos"];
          excludes = ["/var/lib/memos/thumbnails"];
          database = "memos";
          service = "memos";
          hour = 2;
        }
      ];
    }
  ]);
}
