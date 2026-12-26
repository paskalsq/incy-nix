{
  config,
  lib,
  pkgs,
  options,
  ...
}:

let
  cfg = config.programs.incy;
  defaultPackage = pkgs.callPackage ./package.nix { };
in
{
  options.programs.incy = {
    enable = lib.mkEnableOption "INCY VPN and proxy client";

    package = lib.mkOption {
      type = lib.types.package;
      default = defaultPackage;
      defaultText = lib.literalExpression "pkgs.callPackage ./package.nix { }";
      description = "The INCY package to install.";
    };

    enableTun = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Configure NixOS for INCY TUN mode:
        - enables PolKit and its setuid pkexec wrapper;
        - loads the `tun` kernel module;
        - installs `/usr/lib/incy/incy-helper-linux.sh` as a root-owned regular file
          matching the packaged helper byte-for-byte (required by both INCY's
          security verification and PolKit's `cc.incy.vpn.policy`);
        - defaults `networking.firewall.checkReversePath` to `"loose"` so
          fwmark-based TUN policy routing (table 100 / fwmark 8888) does not get
          dropped by strict reverse-path filtering.
      '';
    };

    enableSystemProxy = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Enable dconf so INCY's System Proxy mode (`gsettings` backend for
        `org.gnome.system.proxy`) persists settings on GNOME and Wayland
        compositors (niri, Hyprland, Sway, etc.).
      '';
    };

    enableKillSwitch = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Prepare `/var/lib/incy` state directory for INCY's iptables-based
        kill switch journal.
      '';
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        # Exposes bin/incy, desktop entry, icons, and share/polkit-1/actions/cc.incy.vpn.policy
        environment.systemPackages = [ cfg.package ];

        # Keep /usr/bin/incy pointing at the wrapped launcher so INCY's own
        # desktop-file and autostart writers pick up the wrapped binary instead
        # of falling back to /proc/self/exe ($out/opt/incy/bin/incy, unwrapped).
        system.activationScripts.incyBinLink = {
          deps = [ "usrbinenv" ];
          text = ''
            ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root /usr /usr/bin
            ${pkgs.coreutils}/bin/ln -sfn "${cfg.package}/bin/incy" /usr/bin/incy
          '';
        };
      }

      (lib.mkIf cfg.enableSystemProxy {
        programs.dconf.enable = lib.mkDefault true;
      })

      (lib.mkIf cfg.enableTun {
        boot.kernelModules = [ "tun" ];

        # Policy-routed TUN (fwmark 8888 + table 100) requires loose rp_filter
        # so replies from the VPN server arriving on the physical uplink are not dropped.
        networking.firewall.checkReversePath = lib.mkDefault "loose";

        # PolKit policy is picked up automatically from environment.systemPackages
        # (/run/current-system/sw/share/polkit-1/actions/cc.incy.vpn.policy).
        # INCY's escalator resolver looks for /run/wrappers/bin/pkexec, which
        # requires `enablePkexecWrapper` on newer NixOS releases.
        security.polkit = {
          enable = true;
        }
        // lib.optionalAttrs (options.security.polkit ? enablePkexecWrapper) {
          enablePkexecWrapper = lib.mkDefault true;
        };

        # Install the privileged helper at the exact path hardcoded by both
        # INCY's JVM verifier and cc.incy.vpn.policy.
        # It MUST be a regular file (NOT a symlink into /nix/store) because
        # INCY walks every ancestor of `toRealPath()` and rejects group-writable
        # directories like `/nix/store` (mode 1775).
        system.activationScripts.incyHelper = {
          deps = [ "usrbinenv" ];
          text = ''
            ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root /usr /usr/lib /usr/lib/incy
            ${pkgs.coreutils}/bin/install -m 0755 -o root -g root \
              "${cfg.package}/opt/incy/lib/app/resources/bin/incy-helper-linux.sh" \
              /usr/lib/incy/.incy-helper-linux.sh.tmp
            ${pkgs.coreutils}/bin/mv -f \
              /usr/lib/incy/.incy-helper-linux.sh.tmp \
              /usr/lib/incy/incy-helper-linux.sh
          '';
        };
      })

      (lib.mkIf cfg.enableKillSwitch {
        systemd.tmpfiles.rules = [
          "d /var/lib/incy 0755 root root -"
        ];
      })
    ]
  );
}
