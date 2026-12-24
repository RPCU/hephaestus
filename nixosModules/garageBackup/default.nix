{
  config,
  pkgs,
  lib,
  ...
}:
# garage-backup: a lone Garage node (S3) that receives the clusters' backups,
# off the three baremetal hosts and their Ceph. One copy only: it protects data
# that is still live elsewhere, it is not an archive.
#
#   clients --HTTPS :3943--> nginx (allowedClients only) --> garage 127.0.0.1:3900
#
# Not on NetBird: pods can't route to other peers' VPN addresses.
let
  cfg = config.customNixOSModules.garageBackup;
  stateDir = "/var/lib/garage-backup";
  envFile = "${stateDir}/garage.env";
  # 2.6+ has the web admin; nixpkgs' release branch is still on 2.5.
  sources = import ../../npins;
  package =
    (import sources.nixpkgs-unstable { localSystem = pkgs.stdenv.hostPlatform.system; }).garage_2;
  s3Port = 3900;
  rpcPort = 3901;
  adminPort = 3903;
in
{
  options.customNixOSModules.garageBackup = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Run a single-node Garage S3 server for the clusters' backups.";
    };
    hostname = lib.mkOption {
      type = lib.types.str;
      example = "s3.example.org";
      description = ''
        Name of the S3 endpoint, `https://<hostname>:<port>`. Its DNS record
        must point straight at this host (no Cloudflare proxy). Changing it
        needs a new certificate: delete tls.crt in the state directory.
      '';
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 3943;
      description = "Public HTTPS port of the S3 API.";
    };
    allowedClients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "203.0.113.20" ];
      description = ''
        Addresses allowed to connect. Enforced by systemd on nginx.service, as
        the host's firewall is off (base.nix). Empty: nobody but the host.
      '';
    };
    bucket = lib.mkOption {
      type = lib.types.str;
      default = "rpcu-backups";
      description = "Bucket created at first start, and the name of its access key.";
    };
    maxSize = lib.mkOption {
      type = lib.types.str;
      default = "10GB";
      description = ''
        Bucket quota. Once reached, uploads fail, so that backups can't fill
        the disk under the host's other services.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    services = {
      garage = {
        enable = true;
        inherit package;
        # RPC secret and admin token, generated on the host: never in Git or the Nix store.
        environmentFile = envFile;
        settings = {
          replication_factor = 1;
          # Not the default LMDB, which an unclean shutdown can corrupt.
          db_engine = "sqlite";
          metadata_fsync = true;
          data_fsync = true;
          metadata_auto_snapshot_interval = "24h";
          rpc_bind_addr = "127.0.0.1:${toString rpcPort}";
          rpc_public_addr = "127.0.0.1:${toString rpcPort}";
          s3_api = {
            s3_region = "garage";
            api_bind_addr = "127.0.0.1:${toString s3Port}";
          };
          # Admin API and web UI, published by nginx below. Its token can delete
          # every backup.
          admin.api_bind_addr = "127.0.0.1:${toString adminPort}";
        };
      };

      nginx = {
        enable = true;
        virtualHosts.garage-backup = {
          listen = [
            {
              addr = "0.0.0.0";
              inherit (cfg) port;
              ssl = true;
            }
          ];
          onlySSL = true;
          sslCertificate = "${stateDir}/tls.crt";
          sslCertificateKey = "${stateDir}/tls.key";
          locations."/" = {
            proxyPass = "http://127.0.0.1:${toString s3Port}";
            extraConfig = ''
              # S3 signatures cover the Host header, port included: only this
              # endpoint works, not the IP or another name.
              proxy_set_header Host ${cfg.hostname}:${toString cfg.port};
              client_max_body_size 0;
              proxy_request_buffering off;
              proxy_buffering off;
              proxy_read_timeout 300s;
            '';
          };
          # Web UI and the admin API it calls, for the SSO proxy in atlas. Can't
          # clash with S3: bucket names have at least 3 characters.
          locations."~ ^/(ui|v2)/".proxyPass = "http://127.0.0.1:${toString adminPort}";
        };
      };
    };

    systemd.services = {
      garage-backup-secrets = {
        description = "Generate Garage's secrets and TLS certificate once";
        before = [
          "garage.service"
          "nginx.service"
        ];
        requiredBy = [
          "garage.service"
          "nginx.service"
        ];
        path = [ pkgs.openssl ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
        };
        script = ''
          install -d -m 0750 -g ${config.services.nginx.group} ${stateDir}
          if [ ! -s ${envFile} ]; then
            echo "GARAGE_RPC_SECRET=$(openssl rand -hex 32)" > ${envFile}
          fi
          if ! grep -q '^GARAGE_ADMIN_TOKEN=' ${envFile}; then
            echo "GARAGE_ADMIN_TOKEN=$(openssl rand -hex 32)" >> ${envFile}
          fi
          # Self-signed (clients pin it): ports 80/443 aren't free for ACME.
          if [ ! -s ${stateDir}/tls.crt ]; then
            openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
              -nodes -days 3650 -subj "/CN=garage-backup" \
              -addext "subjectAltName=DNS:${cfg.hostname}" \
              -keyout ${stateDir}/tls.key -out ${stateDir}/tls.crt
            chgrp ${config.services.nginx.group} ${stateDir}/tls.key ${stateDir}/tls.crt
            chmod 0640 ${stateDir}/tls.key
            chmod 0644 ${stateDir}/tls.crt
          fi
        '';
      };

      garage-backup-bootstrap = {
        description = "Create the backup bucket, its size cap and its access key";
        after = [ "garage.service" ];
        requires = [ "garage.service" ];
        wantedBy = [ "multi-user.target" ];
        path = [ package ];
        environment = {
          BUCKET = cfg.bucket;
          CAPACITY = cfg.maxSize;
          MAX_SIZE = cfg.maxSize;
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          EnvironmentFile = envFile;
        };
        script = builtins.readFile ./bootstrap.sh;
      };

      nginx.serviceConfig = {
        IPAddressDeny = "any";
        IPAddressAllow = [ "localhost" ] ++ cfg.allowedClients;
      };
    };
  };
}
