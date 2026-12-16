{
  lib,
  stdenvNoCC,
  fetchzip,
  jdk17_headless,
  jdk21_headless,
  mongodb-ce,
  jsvc,
  # MongoDB engine the controller launches. Defaults to Mongo 8 (matches
  # TP-Link's own v6 direction). Override with `mongodb-7_0` for CPUs without
  # AVX (Mongo 8's prebuilt binaries require it):
  #   packages.omada-controller.override { mongodbPackage = pkgs.mongodb-7_0; }
  mongodbPackage ? mongodb-ce,
  # One release: { version, url, hash } from pkgs/sources/. No default —
  # pkgs/omada-versions.nix instantiates this once per file it finds there.
  source,
}:

# TP-Link's official Omada SDN Controller, unpacked from the vendor tarball.
#
# Installs under $out/share/omada-controller with NOTHING in $out/bin: the
# NixOS module drives the controller from a systemd unit via absolute paths, so
# no launcher reaches the system PATH.
#
# The vendor's bin/ isn't packaged at all — the unit spells out the invocation
# control.sh would have made (see javaOpts below) and runs nixpkgs' jsvc. The
# controller launches bin/mongod itself — there is no separate mongod service.
#
# That directory is OMADA_HOME, which the app derives from the canonical location
# of its jars. Its data, properties, logs and work are symlinks to the paths in
# passthru, and they dangle on a host not running the module. The vendor's data
# and properties sit under defaults/ for the module to seed from.
#
# The version/url/hash come from pkgs/sources/; add a release with
# `just update-omada <tarball-url>`.
let
  # The name for systemd's StateDirectory=, LogsDirectory= and CacheDirectory=,
  # which place it under these fixed roots.
  dirName = "omada-controller";
  stateDir = "/var/lib/${dirName}";
  logDir = "/var/log/${dirName}";
  cacheDir = "/var/cache/${dirName}";

  # 6.4 is built for Java 21 (class-file major 65) and its readme documents
  # Java 21 and MongoDB 4.0-8.0; earlier releases document Java 17 and 3.0-8.0.
  isV64 = lib.versionAtLeast source.version "6.4";
  jdk = if isV64 then jdk21_headless else jdk17_headless;
  mongodbMin = if isV64 then "4.0" else "3.0";
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "omada-controller";
  version = source.version;

  src = fetchzip {
    inherit (source) url hash;
    # The archive contains `Omada_Network_Application_.../` *and* `readme.txt`
    # at the top level, so there is no single root to strip.
    stripRoot = false;
  };

  dontConfigure = true;
  dontBuild = true;

  # Purely a repackaging of prebuilt Java bytecode + native mongod deps.
  installPhase = ''
    runHook preInstall

    inner="Omada_Network_Application_v${finalAttrs.version}_linux_x64"
    dst="$out/share/omada-controller"
    mkdir -p "$dst/bin" "$dst/defaults"
    cp -r "$inner"/lib "$dst"/
    cp -r "$inner"/properties "$inner"/data "$dst"/defaults/
    ln -s ${mongodbPackage}/bin/mongod "$dst/bin/mongod"
    ln -s ${stateDir}/data "$dst/data"
    ln -s ${stateDir}/properties "$dst/properties"
    ln -s ${logDir} "$dst/logs"
    ln -s ${cacheDir}/work "$dst/work"

    runHook postInstall
  '';

  # Expose the runtime deps so the module doesn't have to re-thread them.
  passthru = {
    # The symlinks above point at these, and the module creates them from dirName.
    inherit
      dirName
      stateDir
      logDir
      cacheDir
      ;
    inherit jdk;
    mongodb = mongodbPackage;
    # The MongoDB range the release's readme.txt documents; the module asserts
    # the engine is at least mongodbMin and older than 9.
    inherit mongodbMin;
    mongodbSupported = "${mongodbMin}-8.0";
    # jsvc's wrapper closes over the JRE it is built with, so the default one would
    # add a second JDK to the closure.
    jsvc = jsvc.override {
      inherit jdk;
      jre = jdk;
    };
    mainClass = "com.tplink.smb.omada.starter.OmadaLinuxMain";
    # JAVA_OPTS as set by the vendor's control.sh (minus paths the module fills).
    javaOpts = [
      "-server"
    ]
    # Added by 6.4's control.sh.
    ++ lib.optional isV64 "-XX:-UseBASE64Intrinsics"
    ++ [
      "-XX:MaxHeapFreeRatio=60"
      "-XX:MinHeapFreeRatio=30"
      "-XX:+HeapDumpOnOutOfMemoryError"
      "-Djava.awt.headless=true"
      "-Djdk.lang.Process.launchMechanism=vfork"
    ];
  };

  meta = {
    description = "TP-Link Omada SDN Controller (official vendor build)";
    homepage = "https://www.tp-link.com/support/download/omada-software-controller/";
    sourceProvenance = with lib.sourceTypes; [
      binaryBytecode
      binaryNativeCode
    ];
    license = lib.licenses.unfree;
    platforms = [ "x86_64-linux" ];
    # No mainProgram: nothing is intentionally exposed in $out/bin.
  };
})
