{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  makeWrapper,
  patchelf,
  zstd,
  gnutar,
  bash,
  coreutils,
  diffutils,
  gawk,
  gnugrep,
  iproute2,
  iptables,
  procps,
  systemd,
  util-linux,
  glib,
  dconf,
  gsettings-desktop-schemas,
  dbus,
  gtk3,
  gdk-pixbuf,
  pango,
  harfbuzz,
  at-spi2-core,
  cairo,
  libayatana-appindicator,
  libdbusmenu-gtk3,
  gobject-introspection,
  libnotify,
  xdg-utils,
  python3,
  alsa-lib,
  fontconfig,
  freetype,
  libGL,
  zlib,
  libx11,
  libxcursor,
  libxext,
  libxi,
  libxrandr,
  libxrender,
  libxtst,
  libxxf86vm,
}:

let
  pname = "incy";
  manifest = builtins.fromJSON (builtins.readFile ./sources.json);
  inherit (manifest) version sources;

  srcInfo =
    sources.${stdenv.hostPlatform.system}
      or (throw "Unsupported system for INCY: ${stdenv.hostPlatform.system}");

  trayPython = python3.withPackages (ps: [ ps.pygobject3 ]);

  # Privileged helper PATH: every binary invoked by incy-helper-linux.sh
  # (TUN routes, ip rule, setpriv, setsid, flock, DNS via resolvectl or
  # /etc/resolv.conf, and iptables kill switch).
  helperPath = lib.makeBinPath [
    bash
    coreutils
    diffutils
    gawk
    gnugrep
    iproute2
    iptables
    procps
    systemd
    util-linux
  ];

  # GUI runtime PATH: Wayland AppIndicator tray (python3 + pygobject3),
  # System Proxy backends (gsettings + dbus-send), notifications, deep links,
  # and network uplink / killswitch checks.
  runtimeBinPath = lib.makeBinPath [
    trayPython
    glib.bin
    dbus
    libnotify
    xdg-utils
    iproute2
    iptables
  ];

  # Native libraries needed both at link time (autoPatchelfHook) and for
  # dlopen / runtime-extracted JNI/JNA libraries (skiko, sqlite-jdbc, jna, AWT).
  runtimeLibs = [
    stdenv.cc.cc.lib
    alsa-lib
    at-spi2-core
    cairo
    fontconfig
    freetype
    gdk-pixbuf
    glib
    gtk3
    harfbuzz
    libGL
    libayatana-appindicator
    libdbusmenu-gtk3
    pango
    zlib
    libx11
    libxcursor
    libxext
    libxi
    libxrandr
    libxrender
    libxtst
    libxxf86vm
  ];

  giTypelibPath = lib.makeSearchPathOutput "out" "lib/girepository-1.0" [
    at-spi2-core
    gdk-pixbuf
    glib
    gobject-introspection
    gtk3
    harfbuzz
    libayatana-appindicator
    libdbusmenu-gtk3
    pango
  ];
in
stdenv.mkDerivation {
  inherit pname version;

  src = fetchurl {
    inherit (srcInfo) url hash;
  };

  nativeBuildInputs = [
    autoPatchelfHook
    makeWrapper
    patchelf
    zstd
    gnutar
  ];

  buildInputs = runtimeLibs;

  # autoPatchelfHook resolves internal JVM and core FFI shared libraries
  appendRunpaths = [
    "${placeholder "out"}/opt/incy/lib/runtime/lib"
    "${placeholder "out"}/opt/incy/lib/runtime/lib/server"
    "${placeholder "out"}/opt/incy/lib/app/resources/bin"
  ];

  # Stripping Go c-shared libraries (libincycore.so / libxray_ffi.so) or
  # bundled JVM binaries can corrupt them.
  dontStrip = true;

  # Invoke autoPatchelf explicitly in postFixup so we can add $ORIGIN and
  # regenerate libskiko's .sha256 checksum strictly after ELF patching.
  dontAutoPatchelf = true;

  unpackPhase = ''
    runHook preUnpack
    mkdir -p source
    tar --use-compress-program=unzstd -xf "$src" -C source
    cd source
    runHook postUnpack
  '';

  buildPhase = ''
    runHook preBuild
    $CC -shared -fPIC ${./fix-xatom.c} -o libfix-xatom.so -lX11 -ldl
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p \
      "$out/opt" \
      "$out/bin" \
      "$out/libexec" \
      "$out/lib/incy" \
      "$out/share/applications" \
      "$out/share/icons" \
      "$out/share/polkit-1/actions" \
      "$out/share/licenses/incy"

    cp -a opt/incy "$out/opt/incy"
    cp -a usr/share/icons/hicolor "$out/share/icons/"
    ln -s incy.png "$out/share/icons/hicolor/256x256/apps/incy-desktop.png"

    # Install X11 clipboard atom-0 workaround directly into the bundled JDK
    # so it loads automatically without LD_PRELOAD.
    install -Dm755 libfix-xatom.so "$out/opt/incy/lib/runtime/lib/libfix-xatom.so"
    patchelf --add-needed libfix-xatom.so "$out/opt/incy/lib/runtime/lib/libawt_xawt.so"

    # Install worker-frame bootstrapDns injector:
    # INCY 3.9.12 omits `tun.settings.bootstrapDns` while using `mapDns` (198.18.0.2).
    # On Linux systems where /etc/resolv.conf is rewritten to 198.18.0.2, Ferrum then
    # resolves hostname-based VPN servers through mapDns (240.0.0.x) and drops them.
    # Injecting the host's physical DNS (+ fallback 8.8.8.8 / 1.1.1.1) inside the
    # unprivileged worker launcher fixes hostname-based servers in TUN mode.
    cat > "$out/libexec/incy-patch-worker-frame.py" <<'EOF'
#!${python3}/bin/python3
import json
import struct
import sys

HEADER = b"INCY-WORKER/1\n"


def main() -> int:
    if len(sys.argv) != 4:
        return 2
    src_path, dst_path, dns_csv = sys.argv[1], sys.argv[2], sys.argv[3]
    dns_servers = [s.strip() for s in dns_csv.split(",") if s.strip()]
    if not dns_servers:
        return 1

    with open(src_path, "rb") as f:
        raw = f.read()

    if not raw.startswith(HEADER) or len(raw) < len(HEADER) + 4:
        return 1

    (payload_len,) = struct.unpack(">I", raw[len(HEADER) : len(HEADER) + 4])
    payload = raw[len(HEADER) + 4 :]
    if len(payload) != payload_len:
        return 1

    cfg = json.loads(payload.decode("utf-8"))
    modified = False
    for inbound in cfg.get("inbounds", []):
        if not isinstance(inbound, dict) or inbound.get("protocol") != "tun":
            continue
        settings = inbound.get("settings")
        if (
            isinstance(settings, dict)
            and "mapDns" in settings
            and not settings.get("bootstrapDns")
        ):
            settings["bootstrapDns"] = dns_servers
            modified = True

    if not modified:
        return 1

    new_payload = json.dumps(cfg, separators=(",", ":")).encode("utf-8")
    with open(dst_path, "wb") as f:
        f.write(HEADER)
        f.write(struct.pack(">I", len(new_payload)))
        f.write(new_payload)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        sys.exit(1)
EOF
    chmod 0755 "$out/libexec/incy-patch-worker-frame.py"

    # Patch privileged Linux TUN/killswitch helper for NixOS:
    #  1. Use Nix store runtime shell and tool PATHs for every subcommand
    #     (including killswitch-* which do not call worker_lock).
    #  2. Point WORKER_DIR at this immutable store path.
    #  3. Allow /nix/store (root:nixbld, sticky 0:1775) in protected_component
    #     while preserving strict root-only non-writable checks on every other path.
    #  4. Replace hardcoded /bin/kill and /bin/sh with Nix store binaries.
    #  5. Collect physical bootstrap DNS servers before /etc/resolv.conf is
    #     switched to mapDns (198.18.0.2) and inject bootstrapDns inside the
    #     unprivileged worker child.
    helper="$out/opt/incy/lib/app/resources/bin/incy-helper-linux.sh"
    chmod 0755 "$helper"

    substituteInPlace "$helper" \
      --replace-fail '#!/bin/sh' '#!${bash}/bin/sh' \
      --replace-fail 'set -eu' "$(printf 'set -eu\nPATH="%s:/run/current-system/sw/bin:/run/wrappers/bin:/usr/sbin:/usr/bin:/sbin:/bin"\nexport PATH' '${helperPath}')" \
      --replace-fail 'WORKER_DIR=/opt/incy/lib/app/resources/bin' "WORKER_DIR=$out/opt/incy/lib/app/resources/bin" \
      --replace-fail 'WORKER_PATH=/usr/sbin:/usr/bin:/sbin:/bin' 'WORKER_PATH="${helperPath}:/run/current-system/sw/bin:/run/wrappers/bin:/usr/sbin:/usr/bin:/sbin:/bin"' \
      --replace-fail '[ "''${info%%:*}" = 0 ] || return 1' "$(printf '[ "''${info%%%%:*}" = 0 ] || return 1\n  if [ "$1" = /nix/store ] && [ "''${info#*:}" = 1775 ]; then return 0; fi')" \
      --replace-fail '--no-new-privs --reset-env /bin/kill "-$1" "$WORKER_PID" 9>&-' '--no-new-privs --reset-env ${util-linux}/bin/kill "-$1" "$WORKER_PID" 9>&-'

    ${python3}/bin/python3 - "$helper" "$out" "${bash}" "${coreutils}" <<'PY'
import sys

helper_path, out_dir, bash_dir, coreutils_dir = sys.argv[1:5]
with open(helper_path, "r", encoding="utf-8") as f:
    src = f.read()

old_block = """    setsid setpriv --reuid "$CALLER_UID" --regid "$CALLER_GID" "$WORKER_GROUPS" \\
      --bounding-set=-all,+net_admin,+net_raw --inh-caps=-all,+net_admin,+net_raw \\
      --ambient-caps=-all,+net_admin,+net_raw --no-new-privs --reset-env \\
      /bin/sh -c '
        umask 077
        ulimit -c 0
        XRAY_LOCATION_ASSET="$3"; export XRAY_LOCATION_ASSET
        exec "$4" --worker-v1 <"$1" >>"$2" 2>&1
      ' incy-worker "$2.worker" "$4" "$5" "$WORKER_DIR/incy-worker" \\"""

new_block = f"""    BOOTSTRAP_DNS=$(
      {{
        if [ -f /etc/resolv.conf.incy-backup ] && [ ! -L /etc/resolv.conf.incy-backup ]; then
          awk '$1 == "nameserver" && NF >= 2 {{ print $2 }}' /etc/resolv.conf.incy-backup 2>/dev/null || true
        elif [ -r /etc/resolv.conf ]; then
          awk '$1 == "nameserver" && NF >= 2 {{ print $2 }}' /etc/resolv.conf 2>/dev/null || true
        fi
        if resolved_active; then
          resolvectl dns 2>/dev/null | awk -v tun="$WORKER_TUN" '$0 !~ tun {{ for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$/ || $i ~ /^[0-9a-fA-F:]+:[0-9a-fA-F:]+$/) print $i }}' || true
        fi
        printf '%s\\n%s\\n' 8.8.8.8 1.1.1.1
      }} | awk '
        {{
          ip = $1
          sub(/%.*$/, "", ip)
          if (ip !~ /^[0-9a-fA-F:.]+$/) next
          if (ip ~ /^(127\\.|0\\.0\\.0\\.0$|169\\.254\\.|198\\.1[89]\\.|240\\.|::1$|::$|fe80:)/) next
          if (!seen[ip]++) out = (out ? out "," : "") ip
        }}
        END {{ print out }}
      '
    )
    setsid setpriv --reuid "$CALLER_UID" --regid "$CALLER_GID" "$WORKER_GROUPS" \\
      --bounding-set=-all,+net_admin,+net_raw --inh-caps=-all,+net_admin,+net_raw \\
      --ambient-caps=-all,+net_admin,+net_raw --no-new-privs --reset-env \\
      {bash_dir}/bin/sh -c '
        umask 077
        ulimit -c 0
        XRAY_LOCATION_ASSET="$3"; export XRAY_LOCATION_ASSET
        PATCHED=$({coreutils_dir}/bin/mktemp /tmp/incy-worker-frame.XXXXXX 2>/dev/null || true)
        if [ -n "$PATCHED" ] && [ -n "$5" ] && {out_dir}/libexec/incy-patch-worker-frame.py "$1" "$PATCHED" "$5" 2>/dev/null; then
          exec 3<"$PATCHED"
          {coreutils_dir}/bin/rm -f -- "$PATCHED"
          exec "$4" --worker-v1 <&3 3<&- >>"$2" 2>&1
        fi
        [ -z "$PATCHED" ] || {coreutils_dir}/bin/rm -f -- "$PATCHED"
        exec "$4" --worker-v1 <"$1" >>"$2" 2>&1
      ' incy-worker "$2.worker" "$4" "$5" "$WORKER_DIR/incy-worker" "$BOOTSTRAP_DNS" \\"""

assert old_block in src, "Expected setsid setpriv block not found in incy-helper-linux.sh"
with open(helper_path, "w", encoding="utf-8") as f:
    f.write(src.replace(old_block, new_block, 1))
PY

    # Validate shell syntax immediately during build
    ${bash}/bin/sh -n "$helper"

    # Keep an identical copy at $out/lib/incy/incy-helper-linux.sh
    install -Dm755 "$helper" "$out/lib/incy/incy-helper-linux.sh"

    # Install PolKit action policy (authorizes /usr/lib/incy/incy-helper-linux.sh)
    install -Dm644 "$out/opt/incy/lib/app/resources/cc.incy.vpn.policy" \
      "$out/share/polkit-1/actions/cc.incy.vpn.policy"

    # Desktop entry (point Exec at wrapped $out/bin/incy)
    install -Dm644 usr/share/applications/incy.desktop \
      "$out/share/applications/incy.desktop"
    substituteInPlace "$out/share/applications/incy.desktop" \
      --replace-fail 'Exec=/opt/incy/bin/incy %U' "Exec=$out/bin/incy %U"

    # Licenses
    cp -a "$out/opt/incy/lib/app/resources/bin"/LICENSE* "$out/share/licenses/incy/" || true

    # Wrap the launcher (keep opt/incy/bin/incy in place so jpackage finds incy.cfg)
    makeWrapper "$out/opt/incy/bin/incy" "$out/bin/incy" \
      --prefix PATH : "${runtimeBinPath}" \
      --prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath runtimeLibs}:/run/opengl-driver/lib" \
      --prefix XDG_DATA_DIRS : "${gsettings-desktop-schemas}/share/gsettings-schemas/${gsettings-desktop-schemas.name}:${gtk3}/share/gsettings-schemas/${gtk3.name}" \
      --prefix GIO_EXTRA_MODULES : "${dconf.lib}/lib/gio/modules" \
      --prefix GI_TYPELIB_PATH : "${giTypelibPath}" \
      --set-default _JAVA_AWT_WM_NONREPARENTING 1

    runHook postInstall
  '';

  postFixup = ''
    autoPatchelf -- "$out"

    # Ensure core FFI libraries and worker resolve sibling libraries via $ORIGIN
    # even when invoked under setpriv --reset-env.
    for elf in \
      "$out/opt/incy/lib/app/resources/bin/incy-worker" \
      "$out/opt/incy/lib/app/resources/bin/libincycore.so" \
      "$out/opt/incy/lib/app/resources/bin/libxray_ffi.so"; do
      patchelf --add-rpath '$ORIGIN' "$elf"
    done

    # Regenerate Skiko's checksum file after autoPatchelf modifies the .so,
    # otherwise Skiko rejects the patched library and re-extracts an unpatched copy.
    skiko="$out/opt/incy/lib/app/libskiko-linux-${srcInfo.skikoArch}.so"
    sha256sum "$skiko" | awk '{print $1}' > "$skiko.sha256"
  '';

  meta = with lib; {
    description = "Cross-platform proxy and VPN client built on Xray-core";
    homepage = "https://incy.cc/";
    license = licenses.unfree;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "incy";
    sourceProvenance = with sourceTypes; [ binaryNativeCode ];
  };
}
