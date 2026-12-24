# Valkey. The first node is the primary, the others replicate it.
{ lib, pkgs }:
let inherit (lib) mkOption types; in
{
  settings = {
    version = mkOption { type = types.str; default = "9.2.2"; description = "Valkey release."; };
    hash = mkOption { type = types.str; default = "sha256-6rVPOFm2Usfg2fwTQVpy14wNGtn3+1C8TU4DyfmV93U="; description = "Hash of the unpacked release for Ubuntu (noble) on arm64."; };
    maxmemory = mkOption { type = types.nullOr types.str; default = null; example = "512mb"; description = "Memory limit. null = half of the VM's memory."; };
    extraConfig = mkOption { type = types.attrsOf (types.oneOf [ types.str types.int ]); default = { }; description = "Extra valkey.conf directives."; };
  };

  config = { node, fleet, settings }:
    let
      primary = builtins.head fleet.nodes;
      isPrimary = node.name == primary.name;
      dataDir = if node.data.size > 0 then "${node.data.mount}/valkey" else "/var/lib/valkey";

      config = {
        bind = "0.0.0.0";
        protected-mode = "no";
        dir = dataDir;
        appendonly = "yes";
        maxmemory = if settings.maxmemory != null then settings.maxmemory else "${toString (node.memory / 2)}mb";
      } // lib.optionalAttrs (!isPrimary) {
        replicaof = "${primary.addr} 6379";
      } // settings.extraConfig;
    in
    {
      artifacts.valkey = pkgs.fetchzip {
        url = "https://download.valkey.io/releases/valkey-${settings.version}-noble-arm64.tar.gz";
        inherit (settings) hash;
      };

      write_files = [
        { path = "/etc/valkey/valkey.conf"; content = lib.concatStrings (lib.mapAttrsToList (k: v: "${k} ${toString v}\n") config); }
        {
          path = "/etc/systemd/system/valkey.service";
          content = ''
            [Unit]
            Description=Valkey
            Wants=network-online.target
            After=network-online.target
            RequiresMountsFor=/opt/roost/valkey ${dataDir}

            [Service]
            User=valkey
            ExecStart=/opt/roost/valkey/bin/valkey-server /etc/valkey/valkey.conf
            Restart=on-failure
            LimitNOFILE=65535

            [Install]
            WantedBy=multi-user.target
          '';
        }
      ];

      runcmd = [
        "ln -sf /opt/roost/valkey/bin/valkey-* /usr/local/bin/"
        "id valkey >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin valkey"
        "mkdir -p ${dataDir} && chown -R valkey:valkey ${dataDir} && chmod 750 ${dataDir}"
        "systemctl daemon-reload"
        "systemctl enable --now valkey"
      ];

      ready = "valkey-cli ping | grep -q PONG";
      fleetReady = lib.optional (!isPrimary) "valkey-cli info replication | grep -q master_link_status:up";

      notes = lib.optionalString isPrimary ''
        Valkey ${settings.version}: primary ${node.name}, ${toString (builtins.length fleet.nodes - 1)} replica(s)
          roost ${node.name} ssh -- valkey-cli info replication
          from the Mac: valkey-cli -h $(roost ${node.name} ip)'';
    };
}
