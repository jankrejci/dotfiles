# Standby: the full server configuration with the data-owning services stopped
#
# - modules list the units that own data in homelab.activeUnits
# - in standby those units are not wanted at boot, so neither a boot nor a
#   deploy starts them
# - the modules leave out their service IPs, scrape targets, alerts, health
#   checks and dashboard entries, so nothing alerts on a stopped service
# - nginx binds the missing service IPs anyway through nonlocal bind
#
# Only the wanted state changes. A deploy that turns standby on does not stop
# a unit that is already running. Phase 3 replaces the option with
# homelab-active.target. See docs/server-failover.md.
{
  config,
  lib,
  ...
}: let
  cfg = config.homelab;

  # NixOS keys its systemd unit sets by the name without the type suffix.
  unwanted = type:
    lib.genAttrs
    (map (lib.removeSuffix ".${type}") (lib.filter (lib.hasSuffix ".${type}") cfg.activeUnits))
    (_: {wantedBy = lib.mkForce [];});
in {
  options.homelab = {
    standby = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Keep the units in homelab.activeUnits stopped, for the twin that waits to take over";
    };

    activeUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      description = "Units that only run on the active host, as service, timer or target unit names";
    };
  };

  config = lib.mkIf cfg.standby {
    systemd.services = unwanted "service";
    systemd.timers = unwanted "timer";
    systemd.targets = unwanted "target";

    assertions = [
      {
        assertion = lib.all (u: lib.any (t: lib.hasSuffix ".${t}" u) ["service" "timer" "target"]) cfg.activeUnits;
        message = "homelab.activeUnits takes only service, timer and target units";
      }
    ];

    # The vhosts of the stopped services keep their listen addresses, which
    # are not on the dummy interface in standby. Without nonlocal bind nginx
    # would fail to start on them.
    boot.kernel.sysctl."net.ipv4.ip_nonlocal_bind" = 1;
  };
}
