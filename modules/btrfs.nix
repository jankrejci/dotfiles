# btrfs maintenance for every host with a btrfs filesystem
#
# - hourly read-only snapshots on hosts with the @snapshots subvolume, and
#   on the data disk where it has one
# - monthly scrub that verifies every block against its checksum
# - alert on device errors, which a scrub or a normal read records
#
# The snapshots live on the same disk, so they are not a backup. See the
# Snapshots section of docs/server-failover.md.
{
  config,
  lib,
  ...
}: let
  hasBtrfs = lib.any (fs: fs.fsType == "btrfs") (lib.attrValues config.fileSystems);
  hostName = config.homelab.host.hostName;
  dataDir = config.homelab.dataDisk.dir;
in {
  config = lib.mkMerge [
    # Only the root layout of disk-root-filesystem.nix has the @snapshots
    # subvolume. The Raspberry Pi roots have no subvolumes to snapshot.
    (lib.mkIf (config.fileSystems ? "/.snapshots") {
      services.btrbk.instances.btrbk = {
        onCalendar = "hourly";
        settings = {
          # The default format has only the date, so a second snapshot within
          # the same day would collide with the first.
          timestamp_format = "long";
          # The default keeps every snapshot forever, so retention would never
          # delete anything.
          snapshot_preserve_min = "latest";
          snapshot_preserve = "48h 14d 8w 12m";
          # btrbk resolves the subvolumes through their own mounts, so the
          # top-level subvolume does not need to be mounted.
          volume."/" = {
            snapshot_dir = ".snapshots";
            subvolume = {
              home = {};
              # The default name is the last path component, which would be lib.
              "var/lib".snapshot_name = "var-lib";
            };
          };
        };
      };
    })

    # The data disk is a filesystem of its own, so its subvolumes need a
    # snapshot directory on that disk. Only a host that declares it, like m75q
    # through disko, gets these snapshots.
    (lib.mkIf (config.fileSystems ? "${dataDir}/.snapshots") {
      services.btrbk.instances.btrbk.settings.volume.${dataDir} = {
        snapshot_dir = ".snapshots";
        subvolume = {
          immich = {};
          jellyfin = {};
        };
      };
    })

    # A copy of the service state on a second disk, so losing the system disk
    # does not lose /var/lib. It replaces the local borg repositories, which
    # sat on the data disk for the same reason. The first send is full, the
    # following ones only carry the changes since the previous snapshot.
    (lib.mkIf (config.fileSystems ? "/.snapshots" && config.fileSystems ? "${dataDir}/.snapshots") {
      services.btrbk.instances.btrbk.settings = {
        # The default keeps every received snapshot forever.
        target_preserve_min = "latest";
        target_preserve = "48h 14d 8w 12m";
        volume."/".subvolume."var/lib".target = "${dataDir}/.snapshots/var-lib";
      };

      # btrbk refuses to send into a directory that does not exist.
      systemd.tmpfiles.rules = ["d ${dataDir}/.snapshots/var-lib 0700 root root -"];
    })

    (lib.mkIf hasBtrfs {
      # The module picks one mount per device by itself, so the subvolumes of
      # one filesystem are scrubbed once. With a single disk a scrub repairs
      # only the duplicated metadata, but it finds corrupted data before a
      # snapshot holding the only good copy expires.
      services.btrfs.autoScrub.enable = true;

      # The counters are stored on the device and never decrease, so the alert
      # stays until they are reset with btrfs device stats -z after the cause
      # is dealt with. Oneshot keeps it from repeating meanwhile. The metric has
      # one series per error type, and the type label of the alert would make
      # them identical, which fails the whole rule, so they are summed first.
      homelab.alerts.btrfs = [
        {
          alert = "BtrfsDeviceErrors";
          expr = ''sum by (host, device) (node_btrfs_device_errors_total{host="${hostName}"}) > 0'';
          labels = {
            severity = "critical";
            host = hostName;
            type = "host";
            oneshot = "true";
          };
          annotations.summary = "btrfs recorded errors on {{ $labels.device }} of {{ $labels.host }}";
        }
      ];
    })
  ];
}
