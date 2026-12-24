# dj2-cleanroom-instance: build or refresh a Cleanroom copy of a Divine Journey 2
# Prism instance.
#
# Prism updates the CurseForge (Forge) instance; this mirrors its pack content
# into the Cleanroom instance and applies pkgs/dj2/cleanroom.json on top, the
# same file the office server is built from. The jars it adds are fetched by
# Nix with fixed hashes, so the script itself downloads nothing.
{
  lib,
  writeShellApplication,
  fetchurl,
  jq,
  rsync,
  coreutils,
  findutils,
  gnused,
  procps,
  # Java that runs the installer. The instance itself is pointed at javaPath,
  # a path that outlives garbage collection (home/minecraft.nix links it).
  jdk,
  javaPath,
}:

let
  dj2 = lib.importJSON ./cleanroom.json;
  clientSide = lib.filter (m: m.side != "server");

  installer = fetchurl {
    name = "cleanroom-${dj2.cleanroom.version}-installer.jar";
    inherit (dj2.cleanroom.installer) url hash;
  };

  removeMods = map (m: m.file) (clientSide dj2.mods.remove);
  addMods = map (
    m:
    fetchurl {
      name = m.file;
      inherit (m) url hash;
    }
  ) (clientSide dj2.mods.add);

  configFiles = map (c: c.file) (clientSide (dj2.configs or [ ]));

  # Per-player data in an instance's minecraft/: never overwritten by the pack.
  userData = [
    "saves"
    "screenshots"
    "logs"
    "crash-reports"
    "journeymap"
    "local"
    "cache"
    "resourcepacks"
    "shaderpacks"
    "backups"
    "options.txt"
    "optionsof.txt"
    "optionsshaders.txt"
    "servers.dat"
    "servers.dat_old"
    "usercache.json"
    "usernamecache.json"
    "gc.log*"
    "hs_err_pid*"
    "mods-removed"
  ];
in
writeShellApplication {
  name = "dj2-cleanroom-instance";
  runtimeInputs = [
    jq
    rsync
    coreutils
    findutils
    gnused
    procps
  ];
  text = ''
    usage() {
      cat <<EOF
    Usage: dj2-cleanroom-instance <forge-instance> [<cleanroom-instance-name>]

    <forge-instance>  name or path of the Divine Journey 2 instance Prism
                      installed from CurseForge, already on pack ${dj2.pack.version}
    <name>            the Cleanroom instance to create or refresh
                      (default: "Divine Journey 2 (cleanroom)")

    Pack ${dj2.pack.version}, Cleanroom ${dj2.cleanroom.version}, Java ${toString dj2.cleanroom.java}.
    Saves, options, server list and map data of the Cleanroom instance are kept;
    resource packs, shader packs, worlds and maps it lacks are copied over.
    EOF
    }
    [ $# -ge 1 ] && [ "$1" != -h ] && [ "$1" != --help ] || { usage; exit 1; }

    instances="''${PRISM_INSTANCES:-$HOME/.local/share/PrismLauncher/instances}"
    src="$1"; [ -d "$src" ] || src="$instances/$1"
    name="''${2:-Divine Journey 2 (cleanroom)}"
    dst="$instances/$name"
    [ -d "$src/minecraft/mods" ] || { echo "not a Prism instance with mods: $src" >&2; exit 1; }
    [ "$(realpath "$src")" != "$(realpath -m "$dst")" ] || { echo "source and target are the same instance" >&2; exit 1; }

    # The Forge instance must already be on the pinned pack, or the client and
    # the office server would disagree on the mod list.
    have=$(jq -r '.version // empty' "$src/flame/manifest.json" 2>/dev/null || true)
    if [ "$have" != ${lib.escapeShellArg dj2.pack.version} ]; then
      echo "$src is on pack ''${have:-?}, expected ${dj2.pack.version}." >&2
      echo "Update it in Prism first (Edit > Modpack > Change version)." >&2
      exit 1
    fi

    if pgrep -f -- "$dst/minecraft" >/dev/null; then
      echo "\"$name\" is running; close the game first." >&2
      exit 1
    fi

    mkdir -p "$dst/minecraft"
    excludes=(${lib.concatMapStringsSep " " (p: "--exclude=${lib.escapeShellArg "/${p}"}") userData})

    # Pack content: a copy of the Forge instance, deleting what the pack no
    # longer has (old mod versions, removed configs), but nothing of the
    # per-player data listed above.
    rsync -a --delete "''${excludes[@]}" "$src/minecraft/" "$dst/minecraft/"
    # First run only: user data the player had in the Forge instance.
    for f in options.txt optionsof.txt servers.dat; do
      [ -e "$dst/minecraft/$f" ] || [ ! -e "$src/minecraft/$f" ] || cp -a "$src/minecraft/$f" "$dst/minecraft/$f"
    done
    # Packs, worlds and maps the player has in the Forge instance: each entry
    # is copied whole if the Cleanroom instance lacks it, never merged into
    # one that exists (that would mix two states of a world).
    for d in resourcepacks shaderpacks saves journeymap/data/sp journeymap/data/mp; do
      [ -d "$src/minecraft/$d" ] || continue
      mkdir -p "$dst/minecraft/$d"
      for e in "$src/minecraft/$d"/*; do
        [ -e "$e" ] || continue
        [ -e "$dst/minecraft/$d/$(basename "$e")" ] || cp -a "$e" "$dst/minecraft/$d/"
      done
    done
    [ -e "$dst/instance.cfg" ] || cp -a "$src/instance.cfg" "$dst/instance.cfg"
    rsync -a --delete "$src/flame/" "$dst/flame/" 2>/dev/null || true
    [ ! -e "$src/icon.png" ] || cp -a "$src/icon.png" "$dst/"

    # Cleanroom itself: the installer rewrites mmc-pack.json and patches/.
    ${jdk}/bin/java -jar ${installer} mmc \
      --version ${dj2.cleanroom.version} --dir "$dst" \
      --java ${jdk}/bin/java --no-provision-java --no-gui -y

    # Mods: drop what Cleanroom cannot use, add the replacements.
    ${lib.concatMapStringsSep "\n" (
      f: ''rm -f "$dst/minecraft/mods/"${lib.escapeShellArg f}''
    ) removeMods}
    ${lib.concatMapStringsSep "\n" (
      m: ''install -m 644 ${m} "$dst/minecraft/mods/"${lib.escapeShellArg m.name}''
    ) addMods}

    # Extra config files (pkgs/dj2/config/).
    ${lib.concatMapStringsSep "\n" (
      f: ''install -D -m 644 ${./config + "/${f}"} "$dst/minecraft/config/"${lib.escapeShellArg f}''
    ) configFiles}

    # Launcher settings. Java 8 GC tuning from the pack does not apply to 25.
    # The connect timeout keeps HammerLib's splash download from hanging the
    # load screen when its host is unreachable.
    cfg="$dst/instance.cfg"
    set_cfg() {
      if grep -q "^$1=" "$cfg"; then
        sed -i "s|^$1=.*|$1=$2|" "$cfg"
      else
        echo "$1=$2" >> "$cfg"
      fi
    }
    sed -i '/^JavaVersion=/d; /^JavaSignature=/d; /^JavaVendor=/d; /^JavaArchitecture=/d; /^JavaRealArchitecture=/d' "$cfg"
    set_cfg name "$name"
    # Automatic Java picks by Minecraft version (Java 8 for 1.12.2) and
    # overwrites JavaPath on every launch; instances from CurseForge have it on.
    set_cfg AutomaticJava false
    set_cfg OverrideJavaLocation true
    set_cfg JavaPath "${javaPath}"
    set_cfg OverrideJavaArgs true
    # No -XX:+AlwaysPreTouch: with -Xms = -Xmx it makes the whole heap
    # resident at start, about 6 GB of a 13 GB laptop before anything loads.
    # Heap: the live set in play is 2.5-3 GB. A fixed 6 GB heap stays fully
    # resident under ZGC, and with ~2 GB native on top it pushed a 13 GB
    # laptop into a swap freeze. 5 GB max leaves ZGC its headroom; the lower
    # -Xms lets it uncommit what it does not use.
    set_cfg OverrideMemory true
    set_cfg MinMemAlloc 2048
    set_cfg MaxMemAlloc 5120
    set_cfg JvmArgs '"-XX:+UseZGC -XX:+UseCompactObjectHeaders -Dfml.readTimeout=90 -Dsun.net.client.defaultConnectTimeout=5000 -Dsun.net.client.defaultReadTimeout=15000 -Xlog:gc*:file=gc.log:time,uptime:filecount=5,filesize=20m"'

    echo "\"$name\": pack ${dj2.pack.version}, Cleanroom ${dj2.cleanroom.version}, $(find "$dst/minecraft/mods" -maxdepth 1 -name '*.jar' | wc -l) mods."
  '';
}
