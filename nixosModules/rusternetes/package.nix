# Rūsternetes: the Kubernetes API server, scheduler, controller manager,
# kubelet and kube-proxy, rewritten in Rust, in one binary.
#
# No console: it is a separate Node build (`console/`) that the API server
# only serves when --console-dir is given.
{
  lib,
  rustPlatform,
  protobuf,
}:
let
  src = (import ../../npins).rusternetes;
  cargoToml = lib.importTOML "${src}/Cargo.toml";
in
rustPlatform.buildRustPackage {
  pname = "rusternetes";
  version = "${cargoToml.workspace.package.version}-${builtins.substring 0 8 src.revision}";
  inherit src;

  cargoLock = {
    lockFile = "${src}/Cargo.lock";
    # The SQLite store, the only dependency that is not on crates.io
    outputHashes."rhino-0.1.0" = "sha256-vStSPE87s8HAXw62hpRaZW6u7lu/p7cg850WrqUczTM=";
  };

  cargoBuildFlags = [
    "--package"
    "rusternetes"
    "--features"
    "sqlite"
  ];

  # protoc, for the CSI and OpenAPI definitions (crates/*/build.rs)
  nativeBuildInputs = [ protobuf ];

  # Upstream's tests want a container runtime, iptables and root;
  # tests/rusternetesInit.nix runs the binary in a virtual machine instead.
  doCheck = false;

  meta = {
    description = "Kubernetes reimplemented in Rust, as a single binary";
    homepage = "https://github.com/calfonso/rusternetes";
    license = lib.licenses.asl20;
    mainProgram = "rusternetes";
    platforms = lib.platforms.linux;
  };
}
