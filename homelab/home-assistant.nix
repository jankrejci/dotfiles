# Home Assistant with MQTT integration
#
# Architecture: HA receives device data from zigbee2mqtt via MQTT broker,
# stores history in PostgreSQL, and exposes metrics to Prometheus. All traffic
# flows through localhost except the nginx reverse proxy on VPN interface.
#
# Zigbee stack:
#   Nabu Casa ZBT-2 coordinator -> zigbee2mqtt -> mosquitto MQTT -> Home Assistant
#
# Data flow:
#   Devices -> HA -> PostgreSQL recorder, 30 day retention
#           -> HA -> /api/prometheus -> Prometheus scraper
#
# Secrets: Location data and API keys go in /var/lib/hass/secrets.yaml,
# referenced via "!secret key_name" in HA config. Not managed by Nix.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.home-assistant;
  # Stopped on the standby twin, see homelab/standby.nix.
  active = !config.homelab.standby;
  global = config.homelab.global;
  services = config.homelab.services;
  domain = global.domain;
  haDomain = "${cfg.subdomain}.${domain}";
in {
  options.homelab.home-assistant = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable Home Assistant";
    };

    ip = lib.mkOption {
      type = lib.types.str;
      description = "IP address for nginx to listen on";
    };

    port = lib.mkOption {
      type = lib.types.port;
      description = "Port for Home Assistant web interface";
    };

    subdomain = lib.mkOption {
      type = lib.types.str;
      default = "hass";
      description = "Subdomain for Home Assistant";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.homelab.postgresql.enable;
        message = "homelab.home-assistant requires homelab.postgresql.enable = true";
      }
      {
        assertion = config.homelab.mosquitto.enable;
        message = "homelab.home-assistant requires homelab.mosquitto.enable = true";
      }
      {
        assertion = config.homelab.sso-proxy.enable;
        message = "homelab.home-assistant requires homelab.sso-proxy.enable = true";
      }
    ];

    # nixpkgs adds a target that is wanted at boot and wants the service itself.
    homelab.activeUnits = ["home-assistant.service" "home-assistant.target"];

    # Register IP for services dummy interface
    homelab.serviceIPs = lib.mkIf active [cfg.ip];
    networking.hosts.${cfg.ip} = [haDomain];

    # Firewall: allow HTTPS on VPN interface
    networking.firewall.interfaces."${services.netbird.interface}".allowedTCPPorts = [
      services.https.port
    ];

    # PostgreSQL database for Home Assistant recorder
    services.postgresql = {
      ensureDatabases = ["hass"];
      ensureUsers = [
        {
          name = "hass";
          ensureDBOwnership = true;
        }
      ];
    };

    services.home-assistant = {
      enable = true;
      # Minimal components: MQTT for zigbee2mqtt, prometheus for metrics
      extraComponents = [
        "mqtt"
        "prometheus"
      ];
      # psycopg2 required for PostgreSQL recorder backend
      extraPackages = ps: [ps.psycopg2];
      config = {
        homeassistant = {
          name = "Home";
          unit_system = "metric";
          time_zone = "Europe/Prague";
          # Trust nginx proxy
          external_url = "https://${haDomain}";
          internal_url = "http://127.0.0.1:${toString cfg.port}";
        };
        http = {
          server_host = "127.0.0.1";
          server_port = cfg.port;
          use_x_forwarded_for = true;
          trusted_proxies = ["127.0.0.1"];
        };
        # PostgreSQL recorder for long-term storage
        recorder = {
          db_url = "postgresql://@/hass";
          purge_keep_days = 30;
        };
        # Prometheus metrics endpoint without auth for internal scraping
        prometheus.requires_auth = false;
        # MQTT auto-discovery for zigbee2mqtt devices
        mqtt = {};
        # Required default integrations
        default_config = {};
      };
    };

    # Order after hard and soft dependencies
    systemd.services.home-assistant = {
      after = ["postgresql.service" "mosquitto.service" "zigbee2mqtt.service"];
      requires = ["postgresql.service"];
      wants = ["mosquitto.service" "zigbee2mqtt.service"];
    };

    # Register as oauth2-proxy protected virtualHost
    services.oauth2-proxy.nginx.virtualHosts.${haDomain} = {};

    # Nginx reverse proxy.
    # Uses explicit listen + onlySSL instead of forceSSL because the
    # oauth2-proxy nginx module adds auth_request to the vhost-level
    # extraConfig, which would break the HTTP redirect server block.
    services.nginx.virtualHosts.${haDomain} = {
      listen = [
        {
          addr = cfg.ip;
          port = services.https.port;
          ssl = true;
        }
      ];
      onlySSL = true;
      useACMEHost = domain;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString cfg.port}";
        proxyWebsockets = true;
        recommendedProxySettings = true;
      };
    };

    # Dashboard entry
    homelab.dashboardEntries = lib.mkIf active [
      {
        name = "HomeAssistant";
        url = "https://${haDomain}";
        icon = ../assets/dashboard-icons/homeassistant.svg;
      }
    ];

    # Prometheus scrape target for HA metrics
    homelab.scrapeTargets = lib.mkIf active [
      {
        job = "home-assistant";
        metricsPath = "/metrics/home-assistant";
      }
    ];

    # Metrics endpoint via nginx proxy
    services.nginx.virtualHosts."metrics".locations."/metrics/home-assistant".proxyPass = "http://127.0.0.1:${toString cfg.port}/api/prometheus";

    # Health check
    homelab.healthChecks = lib.mkIf active [
      {
        name = "Home Assistant";
        script = pkgs.writeShellApplication {
          name = "health-check-home-assistant";
          runtimeInputs = [pkgs.systemd];
          text = ''
            systemctl is-active --quiet home-assistant.service
          '';
        };
        timeout = 10;
      }
    ];

    # Alert
    homelab.alerts.home-assistant = lib.mkIf active [
      {
        alert = "HomeAssistantDown";
        expr = ''node_systemd_unit_state{name="home-assistant.service",state="active",host="${config.homelab.host.hostName}"} == 0'';
        labels = {
          severity = "critical";
          host = config.homelab.host.hostName;
          type = "service";
        };
        annotations.summary = "Home Assistant is down";
      }
    ];

    # Register backup job for borg backup with database dump
    homelab.backup.jobs = [
      {
        name = "hass";
        paths = ["/var/lib/hass"];
        excludes = [
          "/var/lib/hass/.cache"
          "/var/lib/hass/tts"
        ];
        database = "hass";
        service = "home-assistant";
        hour = 3;
      }
    ];
  };
}
