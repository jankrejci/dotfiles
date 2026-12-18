# User-level Netbird client for desktop SSO authentication.
# Users authenticate via SSO through the tray UI, enabling user-based policies.
# Mutually exclusive with netbird-homelab (system client for servers).
#
# Profiles allow switching between Netbird instances without re-enrollment.
# The daemon stores profiles in $NB_STATE_DIR/{username}/{profile}.json, except
# the default profile which lives at $NB_STATE_DIR/default.json, and enriches
# the JSON after connecting. We seed minimal JSON via tmpfiles type "f" which
# only creates the file if missing, so a host that already has a default.json
# keeps it until it is moved aside by hand.
#
# Migrating a host enrolled when the self-hosted instance was the "selfhosted"
# profile, which keeps its peer key and so avoids a new SSO enrollment:
#
#   cd ~/.local/netbird-user
#   jq -r '.ManagementURL.Host' default.json jkr/selfhosted.json
#
# Move only if selfhosted.json holds the self-hosted instance and default.json
# holds another server. Neither profile may be active during the move. Without
# another profile to select, run "netbird-user down" first and "netbird-user up"
# afterwards, from the machine itself because that drops VPN access.
#
#   mv -n default.json default.json.netbird-cloud.bak
#   mv -n jkr/selfhosted.json default.json
#   mv -n jkr/selfhosted.state.json selfhosted.state.json.bak
#
# The backups can be deleted once "netbird-user profile select default" followed
# by "netbird-user up" connects, unless the old enrollment is still wanted.
#
# NOTE: Netbird 0.64.5 creates the per-user profile directory with 0600
# permissions, missing the execute bit. This causes all profile operations to
# fail because os.Stat returns EACCES and fileExists treats it as "exists".
# We work around this by pre-creating the directory with correct 0700 perms.
#
# WARNING: Netbird has a known routing table conflict issue when running
# multiple instances. The second instance may delete routes from the first.
# See: https://github.com/netbirdio/netbird/issues/2023
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.homelab.netbird-user;
  services = config.homelab.services;
  global = config.homelab.global;
  wrapperDir = config.security.wrapperDir;
  netbirdDir = ".local/netbird-user";

  # Minimal profile JSON with the interface and port. Netbird fills in defaults
  # for missing fields and enriches the JSON after connecting.
  mkProfile = attrs:
    builtins.toJSON ({
        # The daemon takes these only from the profile. The matching NB_
        # variables set flags that only "up" has, so "service run" ignores them.
        WgIface = services.netbird.interface;
        WgPort = services.netbird.port.wireguard;
        # Detect network changes after suspend/resume and trigger reconnection.
        # Defaults to false on Linux, causing stale keepalive timeouts.
        NetworkMonitor = true;
        # Desktops are leaf peers and must never route traffic for others.
        DisableServerRoutes = true;
      }
      // attrs);
  mkManagementUrl = host: {
    Scheme = "https";
    Host = "${host}:443";
  };

  # The daemon keeps the default profile outside the per-user directory.
  profilePath = name:
    if name == "default"
    then "${netbirdDir}/default.json"
    else "${netbirdDir}/%u/${name}.json";

  # CLI wrapper that uses the setcap binary and user daemon socket.
  # No --config flag needed: the daemon derives it from NB_STATE_DIR.
  netbirdUser = pkgs.writeShellScriptBin "netbird-user" ''
    exec ${wrapperDir}/netbird-user-daemon \
      --daemon-addr "unix://$XDG_RUNTIME_DIR/netbird-user/sock" \
      "$@"
  '';

  # UI wrapper connected to user daemon socket
  netbirdUserUI = pkgs.writeShellScriptBin "netbird-user-ui" ''
    exec ${pkgs.unstable.netbird-ui}/bin/netbird-ui \
      -daemon-addr "unix://$XDG_RUNTIME_DIR/netbird-user/sock" \
      "$@"
  '';
in {
  options.homelab.netbird-user = {
    profiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      description = "Named profiles for netbird-user. Keys are profile names, values are JSON config strings using Go url.URL struct format for ManagementURL.";
      example = {
        default = ''{"ManagementURL":{"Scheme":"https","Host":"api.example.com:443"},"WgIface":"nb0"}'';
      };
    };
  };

  config = {
    # The self-hosted Netbird instance is the default profile.
    # The profile sets the interface and port the daemon uses.
    homelab.netbird-user.profiles = lib.mkDefault {
      default = mkProfile {
        ManagementURL = mkManagementUrl "api.${global.domain}";
      };
    };

    # Seed profile JSON files into the per-user profile directory on first login.
    # Type "d" ensures directory exists with 0700 perms, working around the
    # netbird bug that creates it with 0600.
    # Type "f" only creates the file when missing, preserving daemon-enriched config.
    systemd.user.tmpfiles.rules =
      [
        "d %h/${netbirdDir} 0755 - - -"
        # Workaround: netbird 0.64.5 creates this directory with 0600, missing
        # the execute bit. Pre-create with 0700 so profile operations work.
        "d %h/${netbirdDir}/%u 0700 - - -"
        "d %t/netbird-user 0755 - - -"
      ]
      ++ lib.mapAttrsToList
      (name: json: "f %h/${profilePath name} 0600 - - - ${json}")
      cfg.profiles;

    # The client and its tray UI come from unstable to match the server
    # release, see homelab/netbird-server.nix.
    #
    # Grant capabilities to netbird binary for user service
    # Needs NET_ADMIN for interface creation, NET_RAW for raw sockets,
    # BPF for eBPF firewall, NET_BIND_SERVICE for DNS on port 53
    security.wrappers.netbird-user-daemon = {
      source = "${pkgs.unstable.netbird}/bin/netbird";
      owner = "root";
      group = "root";
      capabilities = "cap_net_admin,cap_net_raw,cap_net_bind_service,cap_bpf+ep";
    };

    # Systemd user service for the netbird daemon.
    # Lazy connection, which establishes peer connections on demand instead of
    # a full mesh, is driven by the Enable Lazy Connections toggle in the
    # dashboard. A client env override is only needed to deviate from that
    # account-wide policy, so none is set here.
    systemd.user.services.netbird-user = {
      description = "Netbird user-level VPN client";
      after = ["network.target"];
      wantedBy = ["graphical-session.target"];

      environment = {
        NB_LOG_LEVEL = "info";
        # Store state and logs in user directory instead of /var/lib/netbird
        NB_STATE_DIR = "%h/${netbirdDir}";
        NB_LOG_FILE = "%h/${netbirdDir}/client.log";
      };

      serviceConfig = {
        Type = "simple";
        # No --config flag: the daemon derives config path from NB_STATE_DIR.
        # Profile system expects default profile at $NB_STATE_DIR/default.json.
        # No --hostname either: since 0.84 only "up" and "login" accept it, and
        # the peer name already defaults to the system hostname.
        ExecStart = lib.concatStringsSep " " [
          "${wrapperDir}/netbird-user-daemon"
          "service run"
          "--daemon-addr unix://%t/netbird-user/sock"
        ];
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    # Prevent systemd-networkd from deleting Netbird's routing rules.
    # systemd-networkd deletes "foreign" routing rules on restart, which happens
    # after suspend/resume. This breaks Netbird's fwmark-based routing. Same
    # fix as in netbird-homelab.nix, keep the two in step.
    # See: https://github.com/netbirdio/netbird/issues/4578
    environment.etc."systemd/networkd.conf.d/10-netbird.conf".text = ''
      [Network]
      ManageForeignRoutes=false
      ManageForeignRoutingPolicyRules=false
      ManageForeignNextHops=false
    '';

    environment.systemPackages = [
      netbirdUser
      netbirdUserUI
    ];

    # Tray UI as a user service instead of XDG autostart. Autostart runs
    # only at login, so a mid-session exit left the tray dead until the
    # next login. The UI exits silently without reporting failure, so
    # restart unconditionally to self-heal.
    systemd.user.services.netbird-user-ui = {
      description = "Netbird user VPN tray UI";
      partOf = ["graphical-session.target"];
      after = ["graphical-session.target" "netbird-user.service"];
      wantedBy = ["graphical-session.target"];

      # SSO login opens the browser via xdg-open, which on GNOME delegates
      # to gio and flatpak to launch the default browser. NixOS overrides
      # PATH for units with the listed packages only, so the system profile
      # must be included explicitly to reach those handlers.
      path = [pkgs.xdg-utils "/run/current-system/sw"];

      serviceConfig = {
        ExecStart = "${netbirdUserUI}/bin/netbird-user-ui";
        Restart = "always";
        RestartSec = 5;
      };
    };

    # Open firewall for WireGuard port
    networking.firewall.allowedUDPPorts = [services.netbird.port.wireguard];

    # Exclude netbird interfaces from NetworkManager and DHCP.
    # services.netbird.interface, which is nb0, belongs to the default self-hosted
    # profile; wt0 is netbird's built-in default used by the braiins cloud
    # profile.
    networking.networkmanager.unmanaged = lib.mkAfter [services.netbird.interface "wt0"];
    networking.dhcpcd.denyInterfaces = [services.netbird.interface "wt0"];

    # Allow users to configure DNS via systemd-resolved for VPN.
    # Netbird needs to set DNS servers and routing domains for peer resolution.
    # Same pattern used by OpenVPN's update-systemd-resolved script.
    # See also: netbird-homelab.nix has a similar rule for the system service.
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        var start = "org.freedesktop.resolve1.";
        var allowed = [
          "set-dns-servers",
          "set-domains",
          "set-default-route",
          "set-dnssec",
          "set-dns-over-tls",
          "revert"
        ];
        if (action.id.indexOf(start) === 0 &&
            allowed.indexOf(action.id.slice(start.length)) !== -1 &&
            subject.isInGroup("users")) {
          return polkit.Result.YES;
        }
      });
    '';
  };
}
