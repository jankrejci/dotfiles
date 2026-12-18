# Copy the service state of the active server to its standby twin
# `nix run .#sync-twin -- [--dry-run] [--postgres]`
#
# The pre-sync and the rollover night of docs/server-failover.md both run it.
# rsync runs on the standby and pulls from the active host, so the data goes
# straight between the two servers. It authenticates through the forwarded
# agent of the machine running this script, and both ends run rsync as root to
# keep owners, permissions, ACLs and xattrs.
#
# Each state directory is copied to the same path. The standby keeps its bulk
# folders on the data disk and bind mounts them into /var/lib, so the copy of
# /var/lib/immich and /var/lib/jellyfin lands its media there by itself,
# whatever layout the active host has.
{
  pkgs,
  lib,
  nixosConfigurations,
}: let
  nlib = pkgs.lib;
  source = "thinkcenter";
  target = "m75q";
  sourceConfig = nixosConfigurations.${source}.config;
  targetConfig = nixosConfigurations.${target}.config;
  domain = targetConfig.homelab.global.peerDomain;

  # The services whose state moves. PostgreSQL is not here, because the standby
  # runs it for grafana, and only --postgres copies it cold on the rollover
  # night. That copy replaces the whole cluster, the grafana database of the
  # standby included. Prometheus, loki, alertmanager and acme run on the
  # standby too and keep their own state.
  stateDirs = [
    "hass"
    "immich"
    "jellyfin"
    "memos"
    "mosquitto"
    "netbird-mgmt"
    "private/ntfy-sh"
    "private/prusa-obico"
    "redis"
    "vaultwarden"
    "zigbee2mqtt"
  ];

  # A running service would write into the files being replaced.
  stoppedServices = nlib.filter (nlib.hasSuffix ".service") targetConfig.homelab.activeUnits;
in
  pkgs.writeShellApplication {
    name = "sync-twin";
    runtimeInputs = with pkgs; [
      openssh
      gnugrep
    ];
    text = ''
      # shellcheck source=/dev/null
      source ${lib}

      readonly SOURCE="admin@${source}.${domain}"
      readonly TARGET="admin@${target}.${domain}"
      readonly STATE_DIRS=(${nlib.escapeShellArgs stateDirs})
      readonly STOPPED_SERVICES=(${nlib.escapeShellArgs stoppedServices})
      readonly SOURCE_HOST_KEY=${nlib.escapeShellArg "${source}.${domain} ${sourceConfig.homelab.host.hostPubkey}"}

      function require_services_stopped() {
        local states active status=0
        # The unit names come from the flake and are meant to expand here.
        # shellcheck disable=SC2029
        states=$(ssh "$TARGET" systemctl is-active "''${STOPPED_SERVICES[@]}") || status=$?
        # systemctl answers 3 for inactive units, and only ssh itself answers
        # 255. A dropped connection must not read as every service stopped.
        [ "$status" -ne 255 ] || {
          error "Cannot query the services on ${target}"
          exit 1
        }
        active=$(grep -c -x active <<< "$states") || true
        [ "$active" -eq 0 ] || {
          error "$active of the stopped services run on ${target}, it is not in standby"
          exit 1
        }
      }

      # A copy of a running database is not consistent, so PostgreSQL has to
      # be stopped on both hosts. The script leaves stopping it to the
      # operator, as it does for the other services.
      function require_postgres_stopped() {
        local host status
        for host in "$SOURCE" "$TARGET"; do
          status=0
          ssh "$host" systemctl is-active --quiet postgresql.service || status=$?
          # Only ssh itself answers 255, which says nothing about PostgreSQL.
          [ "$status" -ne 255 ] || {
            error "Cannot query PostgreSQL on $host"
            exit 1
          }
          [ "$status" -eq 0 ] || continue
          error "PostgreSQL runs on $host, stop it before copying"
          exit 1
        done
      }

      # The agent holds many keys and sshd gives up after a few, so the inner
      # ssh offers only the key whose public half is found in the agent for
      # the source host. add-ssh-key names that key user-workstation-host, so
      # the lookup works from any workstation. The host key is pinned from
      # the flake.
      function source_public_key() {
        # The list is captured first, because grep leaves at the first match
        # and a still writing ssh-add would die of SIGPIPE, which pipefail
        # reports as a missing key. An empty agent falls through to the error.
        local keys
        keys=$(ssh-add -L) || true
        grep -m1 " $USER-$HOSTNAME-${source}$" <<< "$keys" || {
          error "No key for ${source} in the ssh agent"
          exit 1
        }
      }

      function sync_dir() {
        local -r dir="$1"
        local -r dry_run="$2"
        local -r pubkey="$3"

        info "Syncing /var/lib/$dir"
        # The remote command is built here on purpose, it runs on ${target}.
        # shellcheck disable=SC2029
        ssh -A "$TARGET" "
          set -e
          tmp=\$(mktemp -d)
          trap 'rm -rf \$tmp' EXIT
          echo '$pubkey' > \$tmp/key.pub
          echo '$SOURCE_HOST_KEY' > \$tmp/known_hosts
          sudo --preserve-env=SSH_AUTH_SOCK mkdir -p /var/lib/$dir
          sudo --preserve-env=SSH_AUTH_SOCK rsync -aHAX --numeric-ids --delete --info=stats1 $dry_run \
            --rsync-path='sudo rsync' \
            -e \"ssh -i \$tmp/key.pub -o IdentitiesOnly=yes -o UserKnownHostsFile=\$tmp/known_hosts\" \
            $SOURCE:/var/lib/$dir/ /var/lib/$dir/
        "
      }

      function main() {
        local dry_run=""
        local postgres=false
        local arg
        for arg in "$@"; do
          case "$arg" in
            --dry-run) dry_run="--dry-run" ;;
            --postgres) postgres=true ;;
            *)
              error "Unknown argument: $arg"
              exit 1
              ;;
          esac
        done

        require_ssh_reachable "$SOURCE"
        require_ssh_reachable "$TARGET"
        require_services_stopped
        [ "$postgres" = false ] || require_postgres_stopped

        # A separate declaration keeps the exit status of the substitution, so
        # a missing key stops the script here instead of at the first rsync.
        local pubkey
        pubkey=$(source_public_key)
        readonly pubkey
        local dir
        for dir in "''${STATE_DIRS[@]}"; do
          sync_dir "$dir" "$dry_run" "$pubkey"
        done
        [ "$postgres" = false ] || sync_dir postgresql "$dry_run" "$pubkey"
        info "Done"
      }

      main "$@"
    '';
  }
