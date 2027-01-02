{
  config,
  pkgs,
  lib,
  ...
}:
# Rūsternetes: Kubernetes in one process (API server, scheduler, controllers,
# kubelet, kube-proxy, cluster DNS), on top of containerd.
#
#   rusternetes-certs (once per boot) --> containerd --> rusternetes
#
# Without other option than `enable`, the machine is a whole cluster that keeps
# its state in a SQLite file. Paths of Rūsternetes' source are given from its
# root, at the commit pinned in npins.
let
  cfg = config.customNixOSModules.rusternetes;
  package = pkgs.callPackage ./package.nix { };
  isWorker = cfg.controlPlane != null;
  # Rūsternetes' kubelet and kube-proxy read and write the store themselves,
  # not through the API server: other machines need a store they can reach.
  useEtcd = isWorker || cfg.workers != [ ];
  stateDir = "/var/lib/rusternetes";
  pki = "/etc/rusternetes/pki";

  certs = pkgs.writeShellApplication {
    name = "rusternetes-certs";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnutar
      pkgs.iproute2
      pkgs.kubectl
      pkgs.openssl
    ];
    text = builtins.readFile ./certs.sh;
  };

  # What must not be open to everyone, in a table of its own, as the hosts'
  # firewall is off (base.nix). Loading it again replaces it.
  #
  # - Local connections are told by their interface: kube-proxy masquerades even
  #   those over loopback (crates/kube-proxy/src/iptables.rs, "nodeport
  #   masquerade"), which then come from any address of the machine.
  # - 10250 (crates/kubelet/src/lib.rs) gives the logs of any pod and the
  #   metrics, without a password. Nothing calls it: the API server goes through
  #   the CRI, and through 10255 (mutual TLS) for the workers' pods
  #   (crates/rusternetes/src/cri_api.rs).
  # - 10053 (crates/rusternetes/src/dns.rs) is the cluster DNS, behind the
  #   Service 10.96.0.10. It also answers questions about any other name.
  # - 2379 (etcd) is the whole state, Secrets included, without a password. The
  #   pods of a worker reach the control plane with the worker's address, so
  #   it is the worker that stops them. At any destination: etcd listens on
  #   every address of the control plane, and the worker only knows one.
  firewall = "+${lib.getExe pkgs.nftables} -f ${pkgs.writeText "rusternetes.nft" ''
    table inet rusternetes
    delete table inet rusternetes
    table inet rusternetes {
      chain input {
        type filter hook input priority filter - 10;
        iif "lo" accept
        tcp dport 10250 drop
        ${lib.optionalString (cfg.workers != [ ]) ''
          ip saddr { ${lib.concatStringsSep ", " cfg.workers} } meta l4proto { tcp, udp } th dport { 2379, 10053 } accept
          tcp dport 2379 drop
        ''}
        iifname != "cni0" meta l4proto { tcp, udp } th dport 10053 drop
      }
      ${lib.optionalString isWorker ''
        chain forward {
          type filter hook forward priority filter - 10;
          iifname "cni0" oifname != "cni0" tcp dport 2379 drop
        }
      ''}
    }
  ''}";

  # Every flag is declared in crates/rusternetes/src/main.rs (struct Args),
  # except the two of the container runtime.
  flags = {
    node-name = config.networking.hostName;
    volume-dir = "${stateDir}/volumes";

    # crates/kubelet/src/backend/mod.rs (struct RuntimeOptions). "crio" is
    # Rūsternetes' name for its CRI v1 client; containerd speaks the same API.
    container-runtime = "crio";
    cri-endpoint = "/run/containerd/containerd.sock";

    tls-cert-file = "${pki}/server.crt";
    tls-key-file = "${pki}/server.key";
    client-ca-file = "${pki}/ca.crt";
    kubelet-client-cert-file = "${pki}/kubelet-client.crt";
    kubelet-client-key-file = "${pki}/kubelet-client.key";
  }
  // (
    if useEtcd then
      {
        storage-backend = "etcd";
        etcd-servers = "http://${if isWorker then cfg.controlPlane else "127.0.0.1"}:2379";
      }
    else
      {
        storage-backend = "sqlite";
        # A file, in spite of its name
        data-dir = "${stateDir}/rusternetes.db";
      }
  )
  // (
    if isWorker then
      {
        # kubelet and kube-proxy only
        worker-only = true;
        api-server-url = "https://${cfg.controlPlane}:6443";
      }
    else
      {
        tls = true;
        # On by default, it makes every caller an administrator
        skip-auth = "false";
      }
  );
in
{
  options.customNixOSModules.rusternetes = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Run Rūsternetes: a whole cluster, or a worker when `controlPlane` is set.";
    };
    controlPlane = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "10.0.0.2";
      description = ''
        IPv4 address of the control plane this machine joins as a worker. It
        starts once its certificates, made on the control plane with
        `rusternetes-certs worker <name> <ip>`, are in /etc/rusternetes/pki.
        <ip> is the address of the worker's default route, which Rūsternetes
        takes as the address of the node (crates/kubelet/src/kubelet.rs,
        detect_internal_ip). With another one the worker is Ready, but
        `kubectl logs` and `kubectl exec` fail on its pods.
      '';
    };
    workers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "10.0.0.3" ];
      description = ''
        On the control plane: IPv4 addresses of its workers. The store is then
        etcd instead of SQLite. Rūsternetes has neither TLS nor a password for
        etcd, which holds the Secrets: only these addresses may connect, and
        the network between must be trusted. They are also the only other
        machines the cluster DNS answers, on the address of the control plane's
        default route: list each address a worker reaches the control plane
        with.
      '';
    };
    podSubnet = lib.mkOption {
      type = lib.types.str;
      default = "10.244.0.0/24";
      description = ''
        IPv4 addresses of this machine's pods, different on each machine. The
        routes between machines are up to the host's configuration.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment = {
      systemPackages = [
        package
        pkgs.kubectl
        pkgs.cri-tools
      ]
      ++ lib.optional (!isWorker) certs;

      # containerd calls the CNI plugins (Rūsternetes leaves the pods' network
      # to the CRI, crates/kubelet/src/runtime.rs). Same bridge as upstream's
      # cni-config/10-rusternetes.conflist.
      etc."cni/net.d/10-rusternetes.conflist".text = builtins.toJSON {
        cniVersion = "1.0.0";
        name = "rusternetes";
        plugins = [
          {
            type = "bridge";
            bridge = "cni0";
            isGateway = true;
            ipMasq = true;
            hairpinMode = true;
            ipam = {
              type = "host-local";
              ranges = [ [ { subnet = cfg.podSubnet; } ] ];
              routes = [ { dst = "0.0.0.0/0"; } ];
            };
          }
          {
            type = "portmap";
            capabilities.portMappings = true;
          }
        ];
      };
    };

    boot = {
      kernelModules = [
        "br_netfilter"
        "overlay"
      ];
      # Same values as nixosModules/kubernetes
      kernel.sysctl = {
        "net.ipv4.tcp_syncookies" = false;
        "vm.swappiness" = 60;
        "net.bridge.bridge-nf-call-iptables" = 1;
        "net.bridge.bridge-nf-call-ip6tables" = 1;
        "net.ipv4.ip_forward" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
        "net.ipv4.tcp_congestion_control" = "bbr";
        "kernel.panic" = 10;
        "fs.inotify.max_user_instances" = 8192;
        "fs.inotify.max_user_watches" = 524288;
      };
    };

    # runc's systemd cgroup driver must stay off (containerd's default):
    # Rūsternetes sends no cgroup parent (crates/kubelet/src/backend/cri.rs),
    # and runc then refuses the path containerd makes up.
    virtualisation.containerd.enable = true;

    services.etcd = lib.mkIf (useEtcd && !isWorker) {
      enable = true;
      listenClientUrls = [ "http://0.0.0.0:2379" ];
      advertiseClientUrls = [ "http://127.0.0.1:2379" ];
    };

    # Hard-coded in crates/kube-proxy/src/iptables.rs (IPTABLES_CMD). Without
    # it kube-proxy stops for good and Services don't answer, on a Ready node.
    systemd.tmpfiles.rules = [
      "L+ /usr/sbin/iptables - - - - ${lib.getExe' pkgs.iptables "iptables"}"
    ];

    systemd.services = {
      # Same reason as in nixosModules/kubernetes
      containerd.serviceConfig.LimitNOFILE = 1048576;

      # etcd starts before rusternetes
      etcd = lib.mkIf (useEtcd && !isWorker) { serviceConfig.ExecStartPre = firewall; };

      rusternetes-certs = lib.mkIf (!isWorker) {
        description = "Certificates of the Rūsternetes cluster";
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${lib.getExe certs} control-plane";
        };
      };

      rusternetes = {
        description = "Rūsternetes ${if isWorker then "worker" else "control plane and node"}";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        requires = [ "containerd.service" ] ++ lib.optional (!isWorker) "rusternetes-certs.service";
        after = [
          "network-online.target"
          "containerd.service"
        ]
        ++ lib.optional (!isWorker) "rusternetes-certs.service"
        ++ lib.optional (useEtcd && !isWorker) "etcd.service";
        unitConfig.ConditionPathExists = lib.mkIf isWorker "${pki}/ca.crt";
        # kube-proxy (crates/kube-proxy/src/iptables.rs) finds ip, modprobe and
        # iptables-restore in the PATH, but not iptables: see tmpfiles above
        path = [
          pkgs.iproute2
          pkgs.iptables
          pkgs.kmod
        ];
        # crates/controller-manager/src/controllers/serviceaccount.rs: the API
        # server finds the same key by itself
        environment.SA_SIGNING_KEY_PATH = "${pki}/sa.key";
        serviceConfig = {
          ExecStartPre = firewall;
          ExecStart = "${lib.getExe package} ${lib.cli.toCommandLineShellGNU { } flags}";
          Restart = "always";
          RestartSec = 5;
          StateDirectory = "rusternetes";
          StateDirectoryMode = "0700";
          LimitNOFILE = 1048576;
        };
      };
    };
  };
}
