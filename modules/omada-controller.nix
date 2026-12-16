{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.omada-controller;

  inherit (lib)
    mkEnableOption
    mkOption
    mkIf
    types
    escapeShellArg
    concatStringsSep
    replaceStrings
    ;

  # Built from the host's pkgs, so the host's unfree config (and any overlay it
  # applies to the inputs) is what governs the build.
  versions = import ../pkgs/omada-versions.nix { inherit (pkgs) lib callPackage; };

  versionAttr = "omada-controller_" + replaceStrings [ "." ] [ "_" ] cfg.version;

  # Dotted again, for the error when a version matches nothing.
  packagedPrefixes = map (
    name: replaceStrings [ "_" ] [ "." ] (lib.removePrefix "omada-controller_" name)
  ) (lib.attrNames (removeAttrs versions [ "omada-controller" ]));

  pkg = cfg.package;
  share = "${pkg}/share/omada-controller";

  # stateDir holds only the backup-worthy state (data/ + properties/).
  state = cfg.stateDir;

  # Non-backed-up locations for everything regenerable.
  inherit (pkg) cacheDir logDir;

  javaOpts = concatStringsSep " " (
    pkg.javaOpts ++ [ "-XX:HeapDumpPath=${logDir}/java_heapdump.hprof" ]
  );

  # Seeds stateDir from the read-only package before start. Runs as root
  # (ExecStartPre '+').
  #
  # Backup contract: stateDir is a single, whole-directory backup target — no
  # exclude list. It holds the MongoDB database and config under data/ and
  # properties/, plus the few megabytes of vendor assets re-copied below. The jars,
  # logs and servlet work dir live outside it.
  preStart = pkgs.writeShellScript "omada-controller-pre-start" ''
    set -euo pipefail

    defaults=${escapeShellArg "${share}/defaults"}
    state=${escapeShellArg state}
    cache=${escapeShellArg cacheDir}
    logs=${escapeShellArg logDir}

    controller_marker="$state/.omada-version"
    mongo_marker="$state/data/check-mongo/LAST_MAIN_VERSION.info"

    # --- version guards: refuse to run backwards over migrated state ---
    # Omada migrates its database in place; mongod rejects a dbpath from a newer
    # release. The vendor's equivalent checks are in install.sh/control.sh, which
    # this package doesn't ship. Both run before anything writes to stateDir.

    # 0 when $1 is the older version.
    older_than() {
      [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$1" ]
    }

    if [ -e "$controller_marker" ]; then
      last_controller="$(cat "$controller_marker")"
      if older_than ${escapeShellArg pkg.version} "$last_controller"; then
        echo "omada-controller: refusing to start Omada ${pkg.version} over state last run by $last_controller." >&2
        echo "  Omada has no downgrade path: the older release cannot read the migrated database." >&2
        echo "  Restore a stateDir backup or an Omada .cfg export taken on ${pkg.version}, or, if" >&2
        echo "  you know this state predates the newer release, delete $controller_marker." >&2
        exit 1
      fi
    fi

    # mongod reads a dbpath at most one major forward, and a major bump has to
    # land on x.0. Stated as the rule rather than control.sh's VALID_VERSIONS
    # list, which would stop checking on any release it hasn't heard of.
    if [ -e "$mongo_marker" ]; then
      now_mongo=${escapeShellArg (lib.versions.majorMinor pkg.mongodb.version)}
      last_mongo="$(cut -d. -f1,2 < "$mongo_marker")"
      now_major="$(echo "$now_mongo" | cut -d. -f1)"
      now_minor="$(echo "$now_mongo" | cut -d. -f2)"
      last_major="$(echo "$last_mongo" | cut -d. -f1)"
      if older_than "$now_mongo" "$last_mongo" ||
         [ "$((now_major - last_major))" -gt 1 ] ||
         { [ "$now_major" -ne "$last_major" ] && [ "$now_minor" -ne 0 ]; }; then
        echo "omada-controller: refusing to start MongoDB ${pkg.mongodb.version} over a database last run by $last_mongo." >&2
        echo "  MongoDB upgrades one release at a time and never downgrades in place." >&2
        if older_than "$now_mongo" "$last_mongo"; then
          echo "  Go back to MongoDB $last_mongo with services.omada-controller.package" >&2
          echo "  (.override { mongodbPackage = ...; }), or restore a backup taken on ${pkg.mongodb.version}." >&2
        else
          echo "  Run every release after $last_mongo in MongoDB's upgrade order (3.0, 3.2, 3.4, 3.6, 4.0, 4.2, 4.4," >&2
          echo "  then each major at x.0) with services.omada-controller.package" >&2
          echo "  (.override { mongodbPackage = ...; }), or restore a .cfg export on an empty stateDir." >&2
          if older_than "$last_mongo" ${escapeShellArg pkg.mongodbMin}; then
            echo "  Omada ${pkg.version} needs MongoDB ${pkg.mongodbMin} or later, so run the releases before ${pkg.mongodbMin}" >&2
            echo "  under an older Omada package." >&2
          fi
        fi
        exit 1
      fi
    fi

    # --- stateDir (backed up): the database + config live directly here ---
    mkdir -p \
      "$state/data/db" "$state/data/keystore" "$state/data/pdf" \
      "$state/data/chromium" "$state/data/autobackup" "$state/data/static" \
      "$state/data/check-mongo" "$cache/work" "$logs"

    # In stateDir, so a restored backup carries the versions it was taken with.
    # The MongoDB marker reuses the vendor's path and format.
    printf '%s\n' ${escapeShellArg pkg.version} > "$controller_marker"
    printf '%s\n' ${escapeShellArg pkg.mongodb.version} > "$mongo_marker"

    # properties: seed once so the controller has something to boot from. It
    # then rewrites the file from the database on every start (the ports live in
    # systemsetting.web_port_setting), so what's here isn't authoritative.
    if [ ! -e "$state/properties/omada.properties" ]; then
      mkdir -p "$state/properties"
      cp "$defaults"/properties/* "$state/properties/"
    fi

    # Vendor assets: small, refreshed each start to track the version.
    # They sit in the backup target only because data/ is one symlink. Replaced
    # wholesale so a downgrade doesn't leave a newer release's files behind.
    for d in html cluster; do
      if [ -e "$defaults/data/$d" ]; then
        rm -rf "$state/data/$d"
        cp -r "$defaults/data/$d" "$state/data/$d"
      fi
    done

    # static/ gets overwritten in place, NOT replaced: the controller downloads
    # device icons for models the release ships no art for into
    # data/static/theme/img, and it only asks TP-Link for templates newer than
    # the version in its database. The database outlives a wipe, so a deleted
    # icon is never re-fetched — it would be gone until the next release.
    if [ -e "$defaults/data/static" ]; then
      cp -r "$defaults"/data/static/. "$state/data/static/"
    fi

    chmod -R u+w "$state/properties" "$state/data"
    chown -R ${cfg.user}:${cfg.group} "$state" "$logs" "$cache/work"

    # Nothing uses this path, but a host upgrading from an older version of this
    # flake still has jars there, which would hold their disk space past a GC.
    rm -rf "$cache/home"
  '';

  # Holds the unit in "activating" until the controller answers on the endpoint
  # control.sh polls, with the statuses control.sh counts as started. The port is
  # re-read on each pass because the controller rewrites it during startup.
  waitReady = pkgs.writeShellScript "omada-controller-wait-ready" ''
    properties=${escapeShellArg "${state}/properties/omada.properties"}
    while :; do
      port="$(sed -n 's/^manage\.http\.port=\([0-9]\+\).*/\1/p' "$properties")"
      code="$(curl -s -I -m 10 -o /dev/null -w '%{http_code}' \
        "http://localhost:''${port:-8088}/actuator/linux/check")"
      case "$code" in 200 | 503) exit 0 ;; esac
      sleep 1
    done
  '';

  # coreutils doesn't install this command.
  archCommand = pkgs.writeShellScriptBin "arch" "exec ${pkgs.coreutils}/bin/uname -m";
in
{
  options.services.omada-controller = {
    enable = mkEnableOption "the TP-Link Omada SDN Controller (native, from the official vendor build)";

    version = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "6.2";
      description = ''
        The version to hold to, written as a dotted prefix: `"6"` follows 6.x,
        `"6.2"` follows 6.2.x, `"6.2.14.11"` pins exactly that release. `null`
        follows the newest version this flake packages, which moves whenever
        you `nix flake update`.

        A prefix reaches only versions this flake packages, and it follows
        TP-Link's releases going forward rather than reaching back.
      '';
    };

    package = mkOption {
      type = types.package;
      default =
        if cfg.version == null then
          versions.omada-controller
        else
          versions.${versionAttr} or (throw ''
            services.omada-controller.version: no packaged release matches "${cfg.version}".
            Packaged versions: ${concatStringsSep ", " packagedPrefixes}.
          '');
      defaultText = lib.literalMD "the newest release matching `version`";
      description = ''
        The Omada controller package. Uses MongoDB 8 (`mongodb-ce`) by default,
        and `jdk21_headless` from 6.4 on (`jdk17_headless` before), the Java
        each release documents. The vendor build and `mongodb-ce` are
        unfree, so your host needs `nixpkgs.config.allowUnfree = true` (or an
        allow-list predicate).

        Set this to build something else, e.g. `.override` on a different
        MongoDB engine.
      '';
    };

    stateDir = mkOption {
      type = types.str;
      default = pkg.stateDir;
      defaultText = lib.literalExpression ''"/var/lib/omada-controller"'';
      readOnly = true;
      description = ''
        The directory to back up. Read-only: relocate it by mounting a subvolume
        or dataset at this path.
      '';
    };

    user = mkOption {
      type = types.str;
      default = "omada";
      description = "User the controller runs as. Owns the state directory (mongod needs stable ownership of its dbpath).";
    };

    group = mkOption {
      type = types.str;
      default = "omada";
      description = "Group the controller runs as.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion =
          pkg.meta.platforms == [ "x86_64-linux" ] -> pkgs.stdenv.hostPlatform.system == "x86_64-linux";
        message = "services.omada-controller: the vendor build is x86_64-linux only.";
      }
      {
        # mongodb-ce follows MongoDB's releases, so `nix flake update` alone can
        # move the engine under an existing database. TP-Link documents 3.0-8.0
        # (4.0-8.0 from 6.4). The ceiling is the major, not 8.0: nixpkgs has
        # no 8.0 package, the default mongodb-ce is already a later 8.x, and
        # a database that 8.x has run can't go back to 8.0 in place. The
        # vendor's scripts don't refuse a newer engine either: install.sh
        # checks only the minimum.
        assertion =
          lib.versionAtLeast pkg.mongodb.version pkg.mongodbMin && lib.versionOlder pkg.mongodb.version "9";
        # No single engine is a safe suggestion: the start guard refuses
        # any engine more than one major from the database's, or older than it.
        message = ''
          services.omada-controller: MongoDB ${pkg.mongodb.version} is outside what the
          controller supports — TP-Link documents MongoDB ${pkg.mongodbSupported} for this release.
        ''
        + (
          if lib.versionOlder pkg.mongodb.version "9" then
            ''
              Pick an engine of at least ${pkg.mongodbMin} with services.omada-controller.package
              (.override { mongodbPackage = ...; }). An existing database has to run every release
              after the one in stateDir, in MongoDB's upgrade order (3.0, 3.2, 3.4, 3.6, 4.0, 4.2,
              4.4, then each major at x.0). Run the releases before ${pkg.mongodbMin} under an older
              Omada package. Or start on an empty stateDir and restore a .cfg export there.
            ''
          else
            ''
              MongoDB doesn't step back in place, so keep the 8.x engine the database last ran
              (an 8.x mongodb-ce from an older nixpkgs, via
              services.omada-controller.package's .override { mongodbPackage = ...; }).
            ''
        );
      }
    ];

    users.groups.${cfg.group} = { };
    users.users.${cfg.user} = {
      isSystemUser = true;
      group = cfg.group;
      home = cfg.stateDir;
      description = "Omada SDN Controller";
    };

    systemd.services.omada-controller = {
      description = "TP-Link Omada SDN Controller";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      # The controller starts mongod through a shell, runs ps every 10 seconds to
      # check it is alive, and runs arch at startup. curl is a documented dependency.
      path = [
        pkg.jdk
        pkg.mongodb
        pkgs.bash
        pkgs.curl
        pkgs.coreutils
        pkgs.procps
        archCommand
      ];

      environment = {
        # Keep any stray $HOME writes out of the backup target.
        HOME = cacheDir;
        # Headless-chromium profile dir for the PDF/report export feature.
        XDG_CONFIG_HOME = "${cfg.stateDir}/data/chromium";
      };

      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        Group = cfg.group;

        StateDirectory = pkg.dirName;

        # Regenerable churn lives here, outside the state dir, so it's not in
        # the backup: /var/log/omada-controller and /var/cache/omada-controller.
        LogsDirectory = pkg.dirName;
        CacheDirectory = pkg.dirName;
        # Writable /run/omada-controller for jsvc's pidfile.
        RuntimeDirectory = "omada-controller";

        # '+' → run the seeding step as root so it can chown the tree.
        ExecStartPre = "+${preStart}";
        ExecStartPost = "${waitReady}";

        # Run jsvc in the foreground (-nodetach) so systemd owns the process
        # directly. Classpath uses Java's own `lib/*` wildcard (expanded by
        # the JVM, NOT the shell — systemd passes it literally, as required).
        ExecStart = concatStringsSep " " [
          "${pkg.jsvc}/bin/jsvc"
          "-nodetach"
          "-pidfile /run/omada-controller/omada.pid"
          "-home ${pkg.jdk.home}"
          "-cwd ${share}/lib"
          "-cp ${share}/lib/*:${share}/properties"
          "-outfile ${logDir}/startup.log"
          "-errfile ${logDir}/startup.log"
          "-procname omada"
          "-showversion"
          javaOpts
          "${pkg.mainClass} start"
        ];

        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        NoNewPrivileges = true;
        LockPersonality = true;
        # AF_NETLINK: the JVM enumerates network interfaces through it.
        # AF_UNIX: mongod's local socket. No MemoryDenyWriteExecute — it would
        # kill the JIT.
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
          "AF_NETLINK"
        ];

        Restart = "on-failure";
        RestartSec = 10;
        # Bounds the wait in ExecStartPost, and so first-boot setup and schema
        # migration. Matches control.sh's 40-minute limit.
        TimeoutStartSec = 2400;
        TimeoutStopSec = 120;
        LimitNOFILE = 65535;
        # Reap the mongod child on stop.
        KillMode = "control-group";
      };
    };
  };
}
