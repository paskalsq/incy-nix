{
  description = "NixOS flake and module for INCY VPN/proxy client with full TUN and System Proxy support";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs =
    {
      self,
      nixpkgs,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f {
            inherit system;
            pkgs = import nixpkgs {
              inherit system;
              config.allowUnfree = true;
            };
          }
        );
    in
    {
      packages = forAllSystems (
        { pkgs, ... }:
        let
          incy = pkgs.callPackage ./package.nix { };
        in
        {
          inherit incy;
          default = incy;
        }
      );

      apps = forAllSystems (
        { system, ... }:
        {
          default = {
            type = "app";
            program = "${self.packages.${system}.default}/bin/incy";
            meta = self.packages.${system}.default.meta;
          };
        }
      );

      overlays.default = final: _prev: {
        incy = final.callPackage ./package.nix { };
      };

      nixosModules = {
        incy = import ./module.nix;
        default = self.nixosModules.incy;
      };

      checks = forAllSystems (
        { system, pkgs }:
        let
          incy = self.packages.${system}.default;
          skikoArch = if system == "aarch64-linux" then "arm64" else "x64";
          nixosEval = nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.default
              (
                { lib, ... }:
                {
                  nixpkgs.config.allowUnfree = true;
                  programs.incy.enable = true;
                  programs.incy.package = incy;
                  boot.loader.grub.enable = false;
                  fileSystems."/" = {
                    device = "none";
                    fsType = "tmpfs";
                  };
                  system.stateVersion = lib.trivial.release;
                }
              )
            ];
          };
        in
        {
          package = incy;

          verify-runtime = pkgs.runCommand "incy-verify-runtime"
            {
              nativeBuildInputs = [
                pkgs.bash
                pkgs.coreutils
                pkgs.diffutils
                pkgs.gawk
                pkgs.gnugrep
                pkgs.patchelf
                pkgs.python3
                pkgs.unzip
              ];
            }
            ''
              set -euo pipefail

              echo "==> 1. Verify incy-worker + libincycore.so + libxray_ffi.so (Ferrum/Xray-core)"
              worker_id="$("${incy}/opt/incy/lib/app/resources/bin/incy-worker" --identify)"
              echo "Worker identify: $worker_id"
              echo "$worker_id" | grep -q '^INCY-WORKER/1 '

              echo "==> 2. Verify incy-helper-linux.sh syntax and NixOS patches"
              helper="${incy}/opt/incy/lib/app/resources/bin/incy-helper-linux.sh"
              cmp -s "$helper" "${incy}/lib/incy/incy-helper-linux.sh"
              ${pkgs.bash}/bin/sh -n "$helper"
              grep -Fq "WORKER_DIR=${incy}/opt/incy/lib/app/resources/bin" "$helper"
              grep -Fq 'if [ "$1" = /nix/store ] && [ "''${info#*:}" = 1775 ]; then return 0; fi' "$helper"
              ! grep -Fq '/bin/kill' "$helper"

              echo "==> 3. Verify PolKit action policy"
              policy="${incy}/share/polkit-1/actions/cc.incy.vpn.policy"
              test -f "$policy"
              grep -Fq '<annotate key="org.freedesktop.policykit.exec.path">/usr/lib/incy/incy-helper-linux.sh</annotate>' "$policy"

              echo "==> 4. Verify Skiko checksum matches patched libskiko"
              skiko="${incy}/opt/incy/lib/app/libskiko-linux-${skikoArch}.so"
              expected_sha="$(cat "$skiko.sha256")"
              actual_sha="$(sha256sum "$skiko" | awk '{print $1}')"
              test "$expected_sha" = "$actual_sha"

              echo "==> 5. Verify X11 clipboard atom-0 fix is linked into libawt_xawt.so"
              patchelf --print-needed "${incy}/opt/incy/lib/runtime/lib/libawt_xawt.so" | grep -Fxq "libfix-xatom.so"

              echo "==> 6. Verify wrapper environment exposes Wayland tray & System Proxy (gsettings)"
              wrapper="${incy}/bin/incy"
              eval "$(sed '/^exec /d' "$wrapper")"
              hash -r

              # Extract incy-tray.py from the app JAR and run its built-in --check
              unzip -p "${incy}/opt/incy/lib/app/incy-desktop-${incy.version}.jar" linux/incy-tray.py > incy-tray.py
              python3 incy-tray.py --check

              # Verify gsettings sees org.gnome.system.proxy schema
              gsettings list-schemas | grep -Fxq "org.gnome.system.proxy"

              # Verify desktop file points to wrapped binary
              grep -Fq "Exec=${incy}/bin/incy %U" "${incy}/share/applications/incy.desktop"

              echo "==> 7. Verify bootstrapDns worker-frame injector"
              python3 - <<'PY'
              import json, struct, subprocess
              hdr = b"INCY-WORKER/1\n"
              cfg = {
                  "inbounds": [{
                      "tag": "tun-in",
                      "protocol": "tun",
                      "settings": {
                          "name": "tun_incy",
                          "autoOutboundsInterface": "auto",
                          "mapDns": {"address": "198.18.0.2", "port": 53, "network": "240.0.0.0", "netmask": "240.0.0.0"}
                      }
                  }]
              }
              raw = json.dumps(cfg).encode()
              with open("in.worker", "wb") as f:
                  f.write(hdr + struct.pack(">I", len(raw)) + raw)
              subprocess.check_call(["${incy}/libexec/incy-patch-worker-frame.py", "in.worker", "out.worker", "10.10.10.1,8.8.8.8,1.1.1.1"])
              out = open("out.worker", "rb").read()
              assert out.startswith(hdr)
              (plen,) = struct.unpack(">I", out[len(hdr):len(hdr)+4])
              parsed = json.loads(out[len(hdr)+4:].decode())
              assert len(out) == len(hdr) + 4 + plen
              assert parsed["inbounds"][0]["settings"]["bootstrapDns"] == ["10.10.10.1", "8.8.8.8", "1.1.1.1"]
              PY

              touch "$out"
            '';

          nixos-module = pkgs.runCommand "incy-verify-nixos-module" { } ''
            set -euo pipefail
            test "${toString nixosEval.config.security.polkit.enable}" = "1"
            test "${toString nixosEval.config.security.wrappers.pkexec.enable}" = "1"
            test "${toString nixosEval.config.security.wrappers.pkexec.setuid}" = "1"
            test "${toString nixosEval.config.programs.dconf.enable}" = "1"
            test "${toString nixosEval.config.networking.firewall.checkReversePath}" = "loose"
            grep -Fxq "tun" <<'EOF'
            ${nixpkgs.lib.concatStringsSep "\n" nixosEval.config.boot.kernelModules}
            EOF
            grep -Fq "/usr/lib/incy/incy-helper-linux.sh" <<'EOF'
            ${nixosEval.config.system.activationScripts.incyHelper.text}
            EOF
            grep -Fq "${incy}" <<'EOF'
            ${nixpkgs.lib.concatMapStringsSep "\n" toString nixosEval.config.environment.systemPackages}
            EOF
            echo "NixOS module configuration verified!"
            touch "$out"
          '';
        }
      );
    };
}
