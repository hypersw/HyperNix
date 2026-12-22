{ config, lib, ... }:

let
  cfg = config.hypersw.ghostHome.mqttLan;
  types = lib.types;
  ipv4 = "([0-9]{1,3}\\.){3}[0-9]{1,3}";
  sources = map (source: ''
    iptables -w -I nixos-fw 1 -p tcp -s ${source} -d ${cfg.address} --dport 8883 -j nixos-fw-accept
  '') cfg.allowedSources;
in
{
  options.hypersw.ghostHome.mqttLan = {
    enable = lib.mkEnableOption "the restricted GhostHome MQTT TLS listener";
    address = lib.mkOption {
      type = types.nullOr (types.strMatching ipv4);
      default = null;
      description = "Reserved IPv4 address on the interface serving LAN MQTT.";
    };
    allowedSources = lib.mkOption {
      type = types.listOf (types.strMatching "${ipv4}/([1-9]|[12][0-9]|3[0-2])");
      default = [ ];
      description = "IPv4 CIDRs allowed to connect, preferably device /32 addresses or a dedicated IoT subnet.";
    };
    certificateFile = lib.mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Absolute runtime path to the server certificate and any intermediate chain.";
    };
    keyFile = lib.mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Absolute runtime path to the server private key, readable by Mosquitto.";
    };
    users = lib.mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          passwordFile = lib.mkOption {
            type = types.str;
            description = "Absolute runtime path to the client password, typically provided by SOPS.";
          };
          acl = lib.mkOption {
            type = types.nonEmptyListOf types.str;
            description = "Explicit Mosquitto topic permissions for this client.";
          };
        };
      });
      default = { };
      description = "Dedicated LAN MQTT identities.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.address != null && cfg.address != "0.0.0.0"
          && !(lib.hasPrefix "127." cfg.address) && cfg.allowedSources != [ ];
        message = "GhostHome MQTT TLS requires a specific LAN address and allowed source CIDRs.";
      }
      {
        assertion = config.networking.firewall.enable && !config.networking.nftables.enable;
        message = "GhostHome MQTT TLS source filtering requires the host's iptables firewall.";
      }
      {
        assertion = cfg.certificateFile != null && cfg.keyFile != null && cfg.users != { }
          && builtins.all (path: lib.hasPrefix "/" path && !(lib.hasPrefix "/nix/store/" path))
            ([ (if cfg.keyFile == null then "" else cfg.keyFile) ] ++ map (user: user.passwordFile) (lib.attrValues cfg.users))
          && !(cfg.users ? ghosthome-smoke);
        message = "GhostHome MQTT TLS requires a certificate, runtime key and passwords, and dedicated LAN identities.";
      }
    ];

    services.mosquitto.listeners = [
      {
        address = cfg.address;
        port = 8883;
        settings = {
          allow_anonymous = false;
          certfile = cfg.certificateFile;
          keyfile = cfg.keyFile;
          tls_version = "tlsv1.2";
        };
        inherit (cfg) users;
      }
    ];

    networking.firewall.extraCommands = lib.mkAfter (''
      iptables -w -I nixos-fw 1 -p tcp --dport 8883 -j nixos-fw-refuse
      ip6tables -w -I nixos-fw 1 -p tcp --dport 8883 -j nixos-fw-refuse
    '' + lib.concatStrings sources);
  };
}
