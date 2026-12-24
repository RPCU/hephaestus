{
  config,
  pkgs,
  lib,
  sources,
  ...
}:
let
  overrides = {
    customHomeManagerModules = { };
    imports = [ ./fastfetchConfig.nix ];
  };
in
{
  services.netbird.enable = true;
  virtualisation.docker.enable = true;
  systemd = {
    network = {
      enable = false;
      networks = {
        "00-lan" = {
          matchConfig.Name = "enp7s0"; # either ens3 or enp1s0, check 'ip addr'
          networkConfig.DHCP = "ipv4";
        };
        "00-wan" = {
          matchConfig.Name = "enp1s0"; # either ens3 or enp1s0, check 'ip addr'
          networkConfig.DHCP = "ipv4";
          address = [
            # replace this subnet with the one assigned to your instance
            "2a01:4f8:1c1b:889d::/64"
          ];
          routes = [
            { Gateway = "fe80::1"; }
          ];
        };
      };
    };
  };
  boot = {
    loader = {
      efi.canTouchEfiVariables = true;
      grub = {
        enable = true;
        device = "/dev/sda";
      };
    };
    initrd = {
      availableKernelModules = [
        "nvme"
        "xhci_pci"
        "usb_storage"
        "uhci_hcd"
        "ehci_pci"
        "ata_piix"
        "megaraid_sas"
        "usbhid"
        "sd_mod"
        "virtio_pci"
        "virtio_scsi"
        "sr_mod"
      ];
      kernelModules = [
        "dm_snapshot"
        "dm-thin-pool"
      ];
      services.lvm.enable = true;
    };
    kernelModules = [
      "kvm-intel"
    ];
  };
  fileSystems = {
    "/" = {
      device = "/dev/disk/by-label/ROOT";
      fsType = "ext4";
    };
    "/boot" = {
      device = "/dev/disk/by-label/BOOT";
      fsType = "ext4";
    };
  };
  swapDevices = [ ];
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
  hardware = {
    cpu.intel.updateMicrocode = lib.mkDefault config.hardware.enableRedistributableFirmware;
  };
  customNixOSModules = {
    sysctlSecure.enable = true;
    ginx.enable = true;
    caCertificates = {
      didactiklabs.enable = true;
    };
    chrony.enable = true;
    # S3 bucket for the clusters' backups: https://garage.rpcu.io:3943, open to
    # the baremetal hosts only (pods leave through them).
    garageBackup = {
      enable = true;
      hostname = "garage.rpcu.io";
      allowedClients = [
        "94.130.140.222" # lucy
        "94.130.140.236" # makise
        "94.130.140.239" # quinn
        "178.63.143.219" # their keepalived address
      ];
    };
    # tandem's co-op relay, a lone replica: players reach UDP 27460 on
    # sunraku's public addresses; /healthz and /metrics stay on loopback.
    # Hosts' tokens, optional (the relay runs open): /etc/tandem-relay/host-tokens (by hand, root 0600).
    tandemRelay = {
      enable = true;
      # zot.rpcu.io/public/tandem-relay, published by RPCU/tandem's CI
      # (image.yaml): the commit's first 8 hex digits, or a version tag.
      tag = "0.4.0";
      # Fetched by Nix, loaded into Docker: Docker can't pull anonymously
      # from zot (see the module's imageDigest).
      imageDigest = "sha256:f0e395ae99456c2adf349aaa47fb189e08eb7b139682d4dd5973fdf0cee6adc2";
      imageHash = "sha256-adks1hZb0m2G8F99/XH1498DLZL6pzoiJk5kQM26KNo=";
    };
  };
  imports = [
    (import ../../users/rpcu {
      inherit
        config
        pkgs
        lib
        sources
        overrides
        ;
    })
  ];
}
