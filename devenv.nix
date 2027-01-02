let
  sources = import ./npins;
in
{
  pkgs,
  lib,
  ...
}:
let
  # The npins lock format is version 8, which requires npins >= 0.5.0.
  # nixpkgs nixos-26.05 still ships 0.4.1 (only reads up to v7), so pull
  # npins from the nixpkgs-unstable pin to match the committed lock format.
  npins = (import sources.nixpkgs-unstable { localSystem = pkgs.stdenv.hostPlatform.system; }).npins;
in
{
  imports = [ "${sources.nixbook}/devenvModules/devenv.nix" ];

  packages =
    (with pkgs; [
      go-task
      jq
      yq-go
      qemu
      docker
      colmena
      grype
      sbomnix
    ])
    ++ [ npins ];

  treefmt.config.programs.prettier.excludes = [
    "assets/dms/plugins/**/translations.js"
  ];

  env.PATH = lib.mkForce "$PWD/scripts:$PATH";

  scripts = {
    # https://devenv.sh/scripts/
    build-iso.exec = ''
      nix-build default.nix -A buildIso "$@"
    '';
    build-qcow2.exec = ''
      nix-build default.nix -A buildQcow2 "$@"
    '';
    test-iso.exec = ''
      set -euo pipefail
      nix-build default.nix -A buildIso "$@"
      # The layouts boot with UEFI, except root-grub (--argstr bootloader grub)
      firmware=(-bios ${pkgs.OVMF.fd}/FV/OVMF.fd)
      if [[ " $* " == *" bootloader grub "* ]]; then firmware=(); fi
      trap 'rm -f test-iso.qcow2' EXIT
      qemu-img create -f qcow2 test-iso.qcow2 50G
      # Installer on the first boot, then the installed disk (/dev/sda)
      qemu-system-x86_64 "''${firmware[@]}" -enable-kvm -cpu host -m 4096 \
        -cdrom ./result/iso/*.iso -boot once=d \
        -drive file=test-iso.qcow2,format=qcow2 \
        -nic user,model=virtio,hostfwd=tcp::2222-:22
    '';
    update-machines.description = "Deploy NixOS configuration to all RPCU cluster nodes via Colmena";
    update-machines.exec = ''
      colmena apply --on @rpcu
    '';
    build-sbom.description = "Generate a CycloneDX SBOM for all (or a specific) NixOS system profile using sbomnix";
    build-sbom.exec = ''
      if [ $# -eq 0 ]; then
        for profile in $(ls profiles/); do
          echo "=== SBOM: $profile ==="
          toplevel=$(nix-build default.nix -A nixosSystem.config.system.build.toplevel --argstr profile "$profile" 2>/dev/null)
          ${pkgs.sbomnix}/bin/sbomnix "$toplevel" --cdx sbom-$profile.json >/dev/null 2>&1
          cat sbom-$profile.json
        done
      else
        toplevel=$(nix-build default.nix -A nixosSystem.config.system.build.toplevel "$@" 2>/dev/null)
        ${pkgs.sbomnix}/bin/sbomnix "$toplevel" --cdx sbom.json >/dev/null 2>&1
        cat sbom.json
      fi
    '';
    check-sbom.description = "Generate SBOM and scan for vulnerabilities with Grype for all (or a specific) profile using sbomnix";
    check-sbom.exec = ''
      if [ $# -eq 0 ]; then
        for profile in $(ls profiles/); do
          echo "=== Scanning: $profile ==="
          toplevel=$(nix-build default.nix -A nixosSystem.config.system.build.toplevel --argstr profile "$profile" 2>/dev/null)
          ${pkgs.sbomnix}/bin/sbomnix "$toplevel" --cdx sbom-$profile.json >/dev/null 2>&1
          ${pkgs.grype}/bin/grype sbom:sbom-$profile.json
        done
      else
        toplevel=$(nix-build default.nix -A nixosSystem.config.system.build.toplevel "$@" 2>/dev/null)
        ${pkgs.sbomnix}/bin/sbomnix "$toplevel" --cdx sbom.json >/dev/null 2>&1
        ${pkgs.grype}/bin/grype sbom:sbom.json
      fi
    '';
    show-k8s-pins.description = "Display already available Kubernetes nixpkgs pins via npins";
    show-k8s-pins.exec = ''
      ${npins}/bin/npins show | grep 'nixpkgs-k8s-'
    '';
    add-k8s-pin.description = "Pin a nixpkgs revision for a specific Kubernetes version via npins";
    add-k8s-pin.exec = ''
      if [ -z "$1" ] || [ -z "$2" ]; then
        echo "Usage: add-k8s-nixpkgs-pin <K8S_VERSION> <NIXPKGS_REV>"
        echo "Example: add-k8s-nixpkgs-pin v1.35.2 24f4544180242cd80bb2492ce6907243bc716e08"
        exit 1
      fi

      K8S_VERSION="$1"
      NIXPKGS_REV="$2"
      NIXPKGS_URL="https://github.com/NixOS/nixpkgs/archive/$NIXPKGS_REV.tar.gz" # Construct URL from revision
      PIN_NAME="nixpkgs-k8s-$K8S_VERSION"

      echo "Adding pin for $PIN_NAME with URL $NIXPKGS_URL and revision $NIXPKGS_REV..."
      ${npins}/bin/npins add github NixOS nixpkgs \
        --name "$PIN_NAME" \
        --branch "master" --frozen \
        --at "$NIXPKGS_REV"
      echo "Nixpkgs pin for Kubernetes $K8S_VERSION added and frozen in npins."
      echo "Remember to add corresponding 'kubeadm-$K8S_VERSION' and 'kubelet-$K8S_VERSION' entries if you haven't already."
    '';
  };

  enterShell = ''
    echo ""
    echo "🔧 Hephaestus development environment loaded"
    echo ""
    echo "Available tools:"
    ${lib.concatStringsSep "\n    " (
      map (pkg: "echo \"  • ${pkg.name or pkg.pname or "unknown"} - ${pkg.meta.description or ""}\"") (
        (with pkgs; [
          go-task
          jq
          yq-go
          qemu
          docker
          colmena
          grype
          sbomnix
        ])
        ++ [ npins ]
      )
    )}
    echo ""
    echo "Available build scripts:"
    echo ""
    echo "  build-iso       - Build bootable NixOS installation ISO image"
    echo "                    Output: ./result/iso/"
    echo "                    Variables: cloud, partition, disk"
    echo "                    Available partitions: $(ls -1 installer/partitions/*.nix 2>/dev/null | xargs -n1 basename | sed 's/.nix//' | tr '\n' ',' | sed 's/,$//')"
    echo "                    Example: build-iso --argstr cloud true --argstr partition root"
    echo ""
    echo "  build-qcow2     - Build compressed QCOW2 disk image for VM/cloud use"
    echo "                    Output: ./result/nixos.qcow2"
    echo "                    Variables: profile"
    PROFILES=$(ls -1 profiles/ 2>/dev/null | tr '\n' ',' | sed 's/,$//')
    echo "                    Available profiles: $PROFILES"
    echo "                    Example: build-qcow2 --argstr profile kaas"
    echo ""
    echo "  build-sbom      - Generate a CycloneDX SBOM for NixOS system profiles"
    echo "                    Output: stdout (JSON)"
    echo "                    Default: all profiles"
    echo "                    Available profiles: $PROFILES"
    echo "                    Example: build-sbom"
    echo "                    Example: build-sbom --argstr profile kaas"
    echo ""
    echo "  check-sbom      - Generate SBOM and scan for vulnerabilities with Grype"
    echo "                    Default: all profiles"
    echo "                    Available profiles: $PROFILES"
    echo "                    Example: check-sbom"
    echo "                    Example: check-sbom --argstr profile kaas"
    echo ""
    echo "  test-iso        - Build ISO and install it in QEMU (needs KVM; 4GB RAM, 50GB disk)"
    echo "                    Variables: cloud, partition, disk"
    echo "                    Example: test-iso --argstr partition small"
    echo ""
    echo "  update-machines - Deploy NixOS configuration to all RPCU cluster nodes via Colmena"
    echo "                    Example: update-machines"
    echo ""
    echo "  show-k8s-pins   - Display already available Kubernetes nixpkgs pins"
    echo "                    Example: show-k8s-pins"
    echo ""
    echo "  add-k8s-pin     - Pin a nixpkgs revision for a specific Kubernetes version"
    echo "                    Usage: add-k8s-pin <K8S_VERSION> <NIXPKGS_REV>"
    echo "                    Example: add-k8s-pin v1.35.2 24f4544180242cd80bb2492ce6907243bc716e08"
    echo ""
  '';
}
