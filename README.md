# INCY NixOS Flake

Nix flake and NixOS module for the [INCY](https://incy.cc/) VPN / proxy client (built on Xray-core / Ferrum), configured so **TUN mode**, **System Proxy mode**, **Kill Switch**, and **Wayland tray** all work properly on NixOS.

Releases are tracked automatically via GitHub Actions ([.github/workflows/update.yml](.github/workflows/update.yml)): every 6 hours it checks [`INCY-DEV/incy-platforms`](https://github.com/INCY-DEV/incy-platforms/releases) for new `desktop-v*` releases, updates `sources.json`, runs `nix flake check -L` to verify all NixOS patches still apply and pass runtime tests, and pushes to `main`.

## Quick Run (Proxy Only / Testing)

```bash
nix run github:paskalsq/incy-nix
```

> Note: **TUN mode** requires system-level PolKit integration and `/usr/lib/incy/incy-helper-linux.sh`, which are configured automatically by the NixOS module below.

## NixOS Configuration (Recommended — Full TUN + System Proxy + Kill Switch)

Add this flake to your NixOS `flake.nix`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    incy = {
      url = "github:paskalsq/incy-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, incy, ... }: {
    nixosConfigurations.nixos = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        incy.nixosModules.default
        {
          programs.incy = {
            enable = true;
            # All enabled by default:
            # enableTun = true;
            # enableSystemProxy = true;
            # enableKillSwitch = true;
          };
        }
      ];
    };
  };
}
```

Then rebuild your system:

```bash
sudo nixos-rebuild switch --flake /path/to/your/nixos-config
```

To pull the latest auto-updated INCY version into your NixOS config:

```bash
nix flake update incy
sudo nixos-rebuild switch --flake /path/to/your/nixos-config
```

## What This Flake Fixes for NixOS

- **TUN mode (`enableTun = true`)**:
  - Installs `/usr/lib/incy/incy-helper-linux.sh` as a root-owned `0755` regular file matching the packaged helper byte-for-byte (required by INCY's helper verifier, which rejects symlinks resolving through group-writable `/nix/store`).
  - Patches `incy-helper-linux.sh` with Nix store paths for `ip`, `iptables`, `setpriv`, `setsid`, `flock`, `ps`, `awk`, `resolvectl`, `systemctl`, `kill`, and `WORKER_DIR`, and allows NixOS's standard `/nix/store` (`0:1775`) in its path-permission check.
  - Injects physical `bootstrapDns` into the Ferrum TUN worker frame before `/etc/resolv.conf` switches to `198.18.0.2` (`mapDns`), preventing hostname-based VPN servers from resolving into the `240.0.0.x` fake-IP pool.
  - Exposes `cc.incy.vpn.policy` to PolKit and enables `security.polkit.enable` + `security.polkit.enablePkexecWrapper` so `/run/wrappers/bin/pkexec` is setuid root.
  - Sets `networking.firewall.checkReversePath = lib.mkDefault "loose"` so policy-routed TUN packets (`fwmark 8888` / `table 100`) are not dropped by strict `rp_filter`.
  - Ensures the `tun` kernel module is loaded.
- **System Proxy (`enableSystemProxy = true`)**:
  - Bundles `gsettings`, `gsettings-desktop-schemas`, `dconf` (`GIO_EXTRA_MODULES`), and `dbus-send` in the wrapper and enables `programs.dconf.enable` so System Proxy works on GNOME, KDE, XFCE, and Wayland compositors (`niri`, Hyprland, Sway, etc.).
- **Desktop & Wayland**:
  - Keeps `/usr/bin/incy` symlinked to the wrapped launcher so INCY's own desktop-file and autostart writers preserve the wrapped environment.
  - Bundles Python + `PyGObject` + `Gtk3` + `AyatanaAppIndicator3` (`GI_TYPELIB_PATH`) for Wayland StatusNotifierItem tray support.
  - Compiles and links `libfix-xatom.so` into `libawt_xawt.so` to prevent the JDK/XWayland clipboard atom-0 crash.
  - Regenerates `libskiko-linux-*.so.sha256` after `autoPatchelf` so Skiko uses the patched native library.
  - Sets `_JAVA_AWT_WM_NONREPARENTING=1` by default for tiling WMs.

## License

This Nix flake, NixOS module, and packaging scripts are licensed under the [MIT + No Capture License (MITNC-1.1)](LICENSE) (`SPDX-License-Identifier: LicenseRef-MITNC-1.1`). The upstream INCY binaries downloaded by this flake remain subject to INCY's own license (`https://incy.cc/licenses`).
