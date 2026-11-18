# LoRaWAN gateway services for TTN using ChirpStack components
#
# Architecture:
# - chirpstack-concentratord: hardware abstraction for SX1301 concentrator
# - chirpstack-udp-forwarder: forwards packets to TTN via Semtech UDP protocol
#
# Gateway EUI-64 identifier is set declaratively per host.
# Derive it from the MAC address: read /sys/class/net/<iface>/address,
# remove colons, uppercase, insert FFFE after first 6 hex chars.
# Example: b8:27:eb:c5:ec:e3 -> B827EBFFFEC5ECE3
#
# GNSS Architecture for RAK2245:
#
# The RAK2245 uses a u-blox MAX-7Q GPS module connected via UART to the RPi.
# PPS signal is internally routed from u-blox to SX1301 on the HAT PCB, not
# exposed to RPi GPIO. This enables precise timing for Class B beaconing.
#
# GPS time sync requires:
# 1. UBX NAV-TIMEGPS messages from u-blox, not just NMEA
# 2. PPS signal captured by SX1301 internal counter
# 3. Correlation between GPS time and PPS timestamp in the HAL
#
# concentratord opens the UART itself. Its HAL call lgw_gps_enable with the
# ubx7 family sends the UBX CFG command that turns on NAV-TIMEGPS, which is
# what gpsd used to do here. Dropping gpsd also drops its rebuild: nixpkgs
# builds gpsd with a GTK GUI, and the stripped build is in no binary cache,
# so it compiled under emulation on almost every lock update.
#
# Without the UBX command the u-blox outputs NMEA only, and concentratord
# fails with "No u-blox GNSS device found" because it requires UBX.
#
# Hardware dependency: GPIO14 must work for UART TX to send UBX commands.
# Some RPi boards have dead GPIO14. Tested: RPi 3B works, RPi 3B+ failed.
# The UART must also be free of the serial console, see modules/raspberry.nix.
#
# Verified after a power cycle: the u-blox has no backup battery, so it starts
# unconfigured, and concentratord alone brings up NAV-TIMEGPS.
#
# GPS sync behavior on startup:
# - First 2-3 NAV-TIMEGPS messages show "lgw_gps_sync failed" while calibrating
# - After ~2 seconds, sync succeeds and warnings stop
# - "GPS time reference is not valid" with 56-year age means sync never worked
#
# Debugging commands:
#   Check GPS protocol: ssh rak2245 'sudo journalctl -u chirpstack-concentratord -n 50 | grep -iE "u-blox|NMEA"'
#   Check GPS sync: ssh rak2245 'sudo journalctl -u chirpstack-concentratord -n 50 | grep -iE "sync|time.*valid"'
#   Raw GPS data: ssh rak2245 'sudo timeout 3 cat /dev/ttyAMA0 | xxd | head -20'
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.lorawan-gateway;
  tomlFormat = pkgs.formats.toml {};

  # concentratord binds these only once the concentrator has started, so the
  # forwarder takes their presence as the sign that it can connect. They live
  # in concentratord's RuntimeDirectory, which systemd removes whenever the
  # service stops, so a crash leaves no stale socket behind.
  runtimeDir = "concentratord";
  eventSocket = "/run/${runtimeDir}/event";
  commandSocket = "/run/${runtimeDir}/command";

  # A forwarder started before the sockets exist panics at once. During a
  # deploy that failure made activation report a failed unit, and deploy-rs
  # rolled the whole generation back.
  waitForConcentratord = pkgs.writeShellApplication {
    name = "wait-for-concentratord";
    text = ''
      until [ -S ${eventSocket} ] && [ -S ${commandSocket} ]; do
        sleep 1
      done
    '';
  };

  # UDP forwarder configuration
  udpForwarderConfig = tomlFormat.generate "udp-forwarder.toml" {
    udp_forwarder = {
      log_level = "INFO";
      log_to_syslog = false;
      servers = [
        {
          server = "${cfg.server}:${toString cfg.port}";
          keepalive_interval_secs = 10;
          keepalive_max_failures = 3;
          forward_crc_ok = true;
          forward_crc_invalid = false;
          forward_crc_missing = false;
        }
      ];
    };
    concentratord = {
      event_url = "ipc://${eventSocket}";
      command_url = "ipc://${commandSocket}";
    };
  };

  # EU868 channel frequencies for 8-channel gateway
  eu868Channels = [
    868100000
    868300000
    868500000
    867100000
    867300000
    867500000
    867700000
    867900000
  ];

  concentratordConfig = tomlFormat.generate "concentratord.toml" {
    concentratord = {
      log_level = "INFO";
      log_to_syslog = false;
      stats_interval = "30s";
      api = {
        event_bind = "ipc://${eventSocket}";
        command_bind = "ipc://${commandSocket}";
      };
    };
    gateway =
      {
        antenna_gain = 2;
        lorawan_public = true;
        model = cfg.model;
        region = cfg.region;
        gateway_id = cfg.eui;
        time_fallback_enabled = true;
        concentrator = {
          multi_sf_channels = eu868Channels;
          lora_std = {
            frequency = 868300000;
            bandwidth = 250000;
            spreading_factor = 7;
          };
          fsk = {
            frequency = 868800000;
            bandwidth = 125000;
            datarate = 50000;
          };
        };
      }
      // lib.optionalAttrs cfg.gnss.enable {
        model_flags = ["GNSS"];
        gnss_dev_path = cfg.gnss.device;
      };
  };

  # Script to reset SX1301 via GPIO17
  # libgpiod v2 syntax: -t toggles after period, trailing 0 exits immediately
  resetScript = pkgs.writeShellApplication {
    name = "sx1301-reset";
    runtimeInputs = [pkgs.libgpiod];
    text = ''
      gpioset -c gpiochip0 -t 100ms,0 17=0
      sleep 0.1
    '';
  };
in {
  options.homelab.lorawan-gateway = {
    enable = lib.mkEnableOption "LoRaWAN gateway services";

    eui = lib.mkOption {
      type = lib.types.strMatching "[0-9A-Fa-f]{16}";
      description = "Gateway EUI-64 identifier, 16 hex characters";
      example = "B827EBFFFEC5ECE3";
    };

    model = lib.mkOption {
      type = lib.types.enum ["rak_2245" "rak_2287" "rak_2247"];
      default = "rak_2245";
      description = "Concentrator model for chirpstack-concentratord";
    };

    region = lib.mkOption {
      type = lib.types.enum ["EU868" "US915" "AU915" "AS923" "CN470" "IN865" "KR920"];
      default = "EU868";
      description = "LoRaWAN frequency plan";
    };

    server = lib.mkOption {
      type = lib.types.str;
      default = "eu1.cloud.thethings.network";
      description = "Network server address for UDP packet forwarding";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 1700;
      description = "Network server UDP port";
    };

    gnss = {
      enable = lib.mkEnableOption "GNSS/GPS support for precise timing and location";

      device = lib.mkOption {
        type = lib.types.str;
        default = "/dev/ttyAMA0";
        description = "Serial device path for GNSS module";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # SX1301 reset service - runs once before concentratord
    systemd.services.sx1301-reset = {
      description = "Reset SX1301 concentrator via GPIO";
      wantedBy = ["multi-user.target"];
      before = ["chirpstack-concentratord.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe resetScript;
      };
    };

    # ChirpStack Concentratord - hardware abstraction for SX1301
    systemd.services.chirpstack-concentratord = {
      description = "ChirpStack Concentratord";
      wantedBy = ["multi-user.target"];
      after = ["sx1301-reset.service"];
      requires = ["sx1301-reset.service"];
      serviceConfig = {
        RuntimeDirectory = runtimeDir;
        ExecStart = "${pkgs.chirpstack-concentratord}/bin/chirpstack-concentratord-sx1301 -c ${concentratordConfig}";
        Restart = "on-failure";
        RestartSec = "5s";
        User = "root";
        Group = "root";
        # Concentratord compares the counter ticks between two PPS pulses with
        # the GPS seconds between them and warns outside 10 ppm. On this HAT the
        # ratio swings by about 0.6 percent every second, gpsd or not, which
        # looks like the counter is not latched by the PPS pulse. Reception and
        # forwarding do not depend on it, only Class B timing does, and the
        # warning wrote a journal line every second. Only this message is
        # dropped, because a lower log level would also hide real warnings.
        LogFilterPatterns = "~xtal error out of expected range";
      };
    };

    # ChirpStack UDP Forwarder - sends packets to TTN
    systemd.services.chirpstack-udp-forwarder = {
      description = "ChirpStack UDP Forwarder";
      wantedBy = ["multi-user.target"];
      after = ["chirpstack-concentratord.service" "network-online.target"];
      # Wants rather than requires, because requires stops the forwarder on
      # every restart of the concentrator, which killed the socket wait and
      # counted each retry at boot as a failure. A running forwarder reconnects
      # to the sockets on its own once the concentrator is back.
      wants = ["chirpstack-concentratord.service" "network-online.target"];
      # Each failed start takes about 6 seconds, so this limit is reached after
      # about 2 minutes. While the concentrator retries its own start, which
      # usually takes about 1 minute, the forwarder waits for the sockets
      # instead of failing, so the limit only counts failures against a running
      # concentrator that does not answer.
      startLimitIntervalSec = 180;
      startLimitBurst = 20;
      onFailure = ["chirpstack-gateway-recover.service"];
      serviceConfig = {
        # The wait keeps the unit activating rather than active, so the alert
        # below still sees a gateway that does not come up. The concentrator's
        # retries have taken 3.5 minutes.
        ExecStartPre = lib.getExe waitForConcentratord;
        TimeoutStartSec = "300s";
        ExecStart = "${pkgs.chirpstack-udp-forwarder}/bin/chirpstack-udp-forwarder -c ${udpForwarderConfig}";
        Restart = "on-failure";
        RestartSec = "5s";
        User = "root";
        Group = "root";
        # The panic message in the journal already explains a failure, while a
        # dump on every restart would keep writing to the SD card during a loop.
        LimitCORE = 0;
      };
    };

    # A DNS failure during a router restart once made the forwarder panic, and
    # every restart then failed to read the gateway id from a concentrator that
    # was still running but no longer answered. Only restarting the concentrator
    # as well ends that. Doing this on every forwarder failure through PartOf
    # would loop, because a forwarder facing a concentrator that does not answer
    # fails every few seconds, faster than a restarted concentrator comes up.
    # Restarting the concentrator alone would skip the forwarder, because a
    # restart only propagates to dependents that are active. The failed state
    # also has to be reset first, or the start limit refuses the new start.
    #
    # OnFailure fires on every failed attempt, even with a retry scheduled, so
    # the script has to check that the forwarder really gave up. Without the
    # check, a deploy made the forwarder fail while the concentrator was starting,
    # and each recovery restarted the concentrator until its own start limit
    # left the gateway down.
    systemd.services.chirpstack-gateway-recover = {
      description = "Restart the LoRaWAN gateway after the forwarder gave up";
      path = [config.systemd.package];
      script = ''
        result=$(systemctl show chirpstack-udp-forwarder.service -p Result --value)
        [ "$result" = "start-limit-hit" ] || exit 0
        systemctl reset-failed chirpstack-udp-forwarder.service
        systemctl restart chirpstack-concentratord.service chirpstack-udp-forwarder.service
      '';
      serviceConfig.Type = "oneshot";
    };

    # The forwarder counts as active for a moment on every restart, so a check of
    # the current state can miss a loop. The share of time spent active cannot.
    homelab.alerts.lorawan-gateway = [
      {
        alert = "LorawanForwarderNotRunning";
        expr = ''avg_over_time(node_systemd_unit_state{name="chirpstack-udp-forwarder.service",state="active",host="${config.homelab.host.hostName}"}[10m]) < 0.5'';
        for = "5m";
        labels = {
          severity = "warning";
          host = config.homelab.host.hostName;
          type = "service";
        };
        annotations.summary = "LoRaWAN gateway is not forwarding, the UDP forwarder keeps failing";
      }
    ];

    # Required packages for GPIO control
    environment.systemPackages = [pkgs.libgpiod];
  };
}
