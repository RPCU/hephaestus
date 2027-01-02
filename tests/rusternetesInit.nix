# Rūsternetes (nixosModules/rusternetes) started from nothing, in virtual
# machines without internet access:
#
#   nix-build tests/rusternetesInit.nix              both tests
#   nix-build tests/rusternetesInit.nix -A single    one machine, SQLite
#   nix-build tests/rusternetesInit.nix -A workers   a control plane and a worker, etcd
let
  sources = import ../npins;
  pkgs = import sources.nixpkgs { };
  inherit (pkgs) lib;

  # The image of every pod of the tests
  image = "localhost/busybox:test";
  busyboxImage = pkgs.dockerTools.buildImage {
    name = "localhost/busybox";
    tag = "test";
    copyToRoot = [ pkgs.busybox ];
    config.Cmd = [ "/bin/sh" ];
  };
  # containerd would pull it from registry.k8s.io
  pauseImage = pkgs.dockerTools.buildImage {
    name = "localhost/pause";
    tag = "test";
    copyToRoot = [ pkgs.kubernetes.pause ];
    config.Entrypoint = [ "/bin/pause" ];
  };

  manifests = pkgs.writeText "manifests.json" (
    builtins.toJSON {
      apiVersion = "v1";
      kind = "List";
      items = [
        {
          apiVersion = "v1";
          kind = "ConfigMap";
          metadata.name = "settings";
          data."motd.txt" = "hello from a ConfigMap";
        }
        {
          apiVersion = "v1";
          kind = "Secret";
          metadata.name = "credentials";
          stringData.password = "hello from a Secret";
        }
        {
          apiVersion = "v1";
          kind = "Pod";
          metadata.name = "files";
          spec = {
            containers = [
              {
                name = "files";
                inherit image;
                command = [
                  "sh"
                  "-c"
                  ''
                    echo "configmap: $(cat /settings/motd.txt)"
                    echo "secret: $(cat /credentials/password)"
                    exec sleep 1000000
                  ''
                ];
                volumeMounts = [
                  {
                    name = "settings";
                    mountPath = "/settings";
                  }
                  {
                    name = "credentials";
                    mountPath = "/credentials";
                  }
                ];
              }
            ];
            volumes = [
              {
                name = "settings";
                configMap.name = "settings";
              }
              {
                name = "credentials";
                secret.secretName = "credentials";
              }
            ];
          };
        }
        {
          apiVersion = "apps/v1";
          kind = "Deployment";
          metadata.name = "web";
          spec = {
            replicas = 2;
            selector.matchLabels.app = "web";
            template = {
              metadata.labels.app = "web";
              spec = {
                # One replica per machine when there are two
                affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
                  {
                    weight = 100;
                    podAffinityTerm = {
                      topologyKey = "kubernetes.io/hostname";
                      labelSelector.matchLabels.app = "web";
                    };
                  }
                ];
                containers = [
                  {
                    name = "web";
                    inherit image;
                    command = [
                      "sh"
                      "-c"
                      "mkdir /www && echo web-answer from $(hostname) > /www/index.html && exec httpd -f -p 8080 -h /www"
                    ];
                    ports = [ { containerPort = 8080; } ];
                  }
                ];
              };
            };
          };
        }
        {
          apiVersion = "v1";
          kind = "Service";
          metadata.name = "web";
          spec = {
            type = "ClusterIP";
            selector.app = "web";
            ports = [
              {
                port = 80;
                targetPort = 8080;
              }
            ];
          };
        }
      ];
    }
  );

  common = {
    imports = [ ../nixosModules/rusternetes ];
    networking.firewall.enable = false;
    environment.variables.KUBECONFIG = "/etc/rusternetes/admin.conf";
    virtualisation = {
      diskSize = 4000;
      memorySize = 2048;
      cores = 2;
      containerd.settings.plugins."io.containerd.grpc.v1.cri".sandbox_image = "localhost/pause:test";
    };
    customNixOSModules.rusternetes.enable = true;
  };

  # `show` runs a command and prints it with its output; `wait_show` retries
  # it until it succeeds.
  helpers = ''
    def show(machine, command):
        output = machine.succeed(command)
        print(f"PROOF {machine.name}$ {command}\n{output}")
        return output

    def wait_show(machine, command, timeout=120):
        machine.wait_until_succeeds(command, timeout=timeout)
        return show(machine, command)

    def refused(machine, command):
        status, output = machine.execute(f"{command} 2>&1")
        print(f"PROOF {machine.name}$ {command}\nrefused, exit code {status}: {output}")
        assert status != 0

    def load_images(machine):
        machine.wait_for_unit("containerd.service")
        for image in ["${pauseImage}", "${busyboxImage}"]:
            machine.succeed(f"ctr --namespace k8s.io images import {image}")

    def check_workloads(machine):
        machine.succeed("kubectl apply -f ${manifests}")

        with subtest("A pod runs and its logs are read"):
            machine.wait_until_succeeds("kubectl get pod files | grep -w Running", timeout=120)
            show(machine, "kubectl get pod files -o wide")
            logs = wait_show(machine, "kubectl logs files | grep .")

        with subtest("A ConfigMap and a Secret are files in the pod"):
            assert "configmap: hello from a ConfigMap" in logs
            assert "secret: hello from a Secret" in logs

        with subtest("A Deployment of two replicas is ready"):
            machine.wait_until_succeeds("kubectl get deployment web | grep -w 2/2", timeout=120)
            show(machine, "kubectl get deployment web")
            show(machine, "kubectl get pods -o wide")

        with subtest("A ClusterIP Service answers from another pod"):
            ip = machine.succeed("kubectl get service web -o jsonpath={.spec.clusterIP}").strip()
            show(machine, "kubectl get service web")
            for name, host in [("by-address", ip), ("by-name", "web.default.svc.cluster.local")]:
                machine.succeed(
                    f"kubectl run {name} --image=${image} --restart=Never --command -- "
                    f"sh -c 'for i in $(seq 20); do wget -T 5 -q -O - http://{host}/; done'"
                )
                wait_show(machine, f"kubectl logs {name} | grep web-answer | sort | uniq -c")
  '';
in
{
  single = pkgs.testers.runNixOSTest {
    name = "rusternetes-single";
    nodes.machine = common;
    testScript = helpers + ''
      with subtest("The API server answers and the node is Ready"):
          load_images(machine)
          machine.wait_for_unit("rusternetes.service")
          wait_show(machine, "kubectl get --raw /readyz")
          machine.wait_until_succeeds("kubectl get nodes | grep -w Ready", timeout=120)
          show(machine, "kubectl get nodes -o wide")

      check_workloads(machine)

      with subtest("A pod can't read the logs of the others on port 10250"):
          logs = ":10250/containerLogs/default/files/files"
          show(machine, f"curl -sS --max-time 5 http://127.0.0.1{logs} | grep configmap")
          refused(machine, f"kubectl exec files -- wget -T 5 -q -O - http://10.244.0.1{logs}")
    '';
  };

  workers = pkgs.testers.runNixOSTest (
    { nodes, ... }:
    let
      address = node: node.networking.primaryIPAddress;
      # Only the network between the two machines, with its default route: what
      # Rūsternetes takes as the address of a node.
      machine = podSubnet: other: {
        imports = [ common ];
        virtualisation.qemu.networkingOptions = lib.mkForce [ ];
        networking = {
          useDHCP = false;
          defaultGateway = {
            address = address other;
            interface = "eth1";
          };
          interfaces.eth1.ipv4.routes = [
            {
              address = lib.head (lib.splitString "/" other.customNixOSModules.rusternetes.podSubnet);
              prefixLength = 24;
              via = address other;
            }
          ];
        };
        customNixOSModules.rusternetes = { inherit podSubnet; };
      };
    in
    {
      name = "rusternetes-workers";
      nodes = {
        controlplane = {
          imports = [ (machine "10.244.0.0/24" nodes.worker01) ];
          customNixOSModules.rusternetes.workers = [ (address nodes.worker01) ];
        };
        worker01 = {
          imports = [ (machine "10.244.1.0/24" nodes.controlplane) ];
          customNixOSModules.rusternetes.controlPlane = address nodes.controlplane;
        };
      };
      testScript = helpers + ''
        start_all()

        with subtest("The control plane answers and its node is Ready"):
            load_images(controlplane)
            controlplane.wait_for_unit("rusternetes.service")
            controlplane.wait_until_succeeds("kubectl get nodes | grep -w Ready", timeout=120)

        # Before the worker joins: its kube-proxy then gives every connection of
        # the machine the worker's address, 192.168.1.99 included
        with subtest("etcd and the cluster DNS only answer the workers"):
            url = "http://${address nodes.controlplane}:2379/version"
            dns = (
                "${pkgs.dnsutils}/bin/dig +time=2 +tries=1 +short "
                "@${address nodes.controlplane} -p 10053 kubernetes.default.svc.cluster.local"
            )
            wait_show(worker01, f"curl -sS --max-time 5 {url}")
            for protocol in ["+notcp", "+tcp"]:
                wait_show(worker01, f"{dns} {protocol} | grep 10.96.0.1")
            worker01.succeed("ip address add 192.168.1.99/24 dev eth1")
            refused(worker01, f"curl -sS --max-time 5 --interface 192.168.1.99 {url}")
            for protocol in ["+notcp", "+tcp"]:
                refused(worker01, f"{dns} {protocol} -b 192.168.1.99")
            worker01.succeed("ip address del 192.168.1.99/24 dev eth1")

        with subtest("A worker joins"):
            load_images(worker01)
            controlplane.succeed(
                "rusternetes-certs worker worker01 ${address nodes.worker01} > /tmp/shared/worker01.tar"
            )
            worker01.succeed(
                "mkdir -p /etc/rusternetes/pki",
                "tar -C /etc/rusternetes/pki -xf /tmp/shared/worker01.tar",
                "systemctl start rusternetes.service",
            )
            controlplane.wait_until_succeeds(
                "kubectl get nodes | grep worker01 | grep -w Ready", timeout=120
            )
            show(controlplane, "kubectl get nodes -o wide")

        check_workloads(controlplane)

        with subtest("The replicas are on both machines, which both serve"):
            pods = show(controlplane, "kubectl get pods -l app=web -o wide")
            assert "controlplane" in pods and "worker01" in pods
            answers = show(controlplane, "kubectl logs by-address | sort | uniq -c")
            assert len(answers.splitlines()) == 2

        with subtest("Logs of a pod of the worker"):
            controlplane.succeed(
                "kubectl run on-worker --image=${image} --restart=Never "
                "--overrides='{\"spec\":{\"nodeName\":\"worker01\"}}' --command -- "
                "sh -c 'echo hello from worker01; exec sleep 1000000'"
            )
            wait_show(controlplane, "kubectl logs on-worker | grep hello")
            show(controlplane, "kubectl exec on-worker -- hostname | grep on-worker")

        with subtest("A pod of the worker can't reach etcd, the worker can"):
            show(worker01, f"curl -sS --max-time 5 {url}")
            # The pod does reach the control plane, at both addresses
            for host in ["${address nodes.controlplane}", "10.244.0.1"]:
                show(controlplane, f"kubectl exec on-worker -- nc -z -w 5 {host} 6443")
                refused(controlplane, f"kubectl exec on-worker -- wget -T 5 -q -O - http://{host}:2379/version")

        with subtest("Port 10250 is closed to other machines"):
            show(controlplane, "curl -sS --max-time 5 http://127.0.0.1:10250/configz | head -c 80")
            refused(worker01, "curl -sS --max-time 5 http://${address nodes.controlplane}:10250/configz")
            refused(controlplane, "curl -sS --max-time 5 http://${address nodes.worker01}:10250/configz")
      '';
    }
  );
}
