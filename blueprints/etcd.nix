# An etcd cluster of all nodes. Give nodes a data disk if you want to rebuild them one at a time: a
# member that comes back empty can't rejoin under its old identity.
{ lib, pkgs }:
let inherit (lib) mkOption types; in
{
  settings = {
    version = mkOption { type = types.str; default = "3.7.5"; description = "etcd release."; };
    hash = mkOption { type = types.str; default = "sha256-7g8Mj2GPsXdfooB9JiiVPgOPgQkK83x8qOkKJ5igXtw="; description = "Hash of the unpacked release."; };
    extraConfig = mkOption { type = types.attrsOf types.anything; default = { }; description = "Extra etcd configuration file keys."; };
  };

  config = { node, fleet, settings }:
    let
      addr = n: if n.addr != null then n.addr else "127.0.0.1"; # a single VM on DHCP
      dataDir = if node.data.size > 0 then "${node.data.mount}/etcd" else "/var/lib/etcd";

      config = {
        inherit (node) name;
        data-dir = dataDir;
        listen-peer-urls = "http://${addr node}:2380";
        initial-advertise-peer-urls = "http://${addr node}:2380";
        initial-cluster = lib.concatMapStringsSep "," (n: "${n.name}=http://${addr n}:2380") fleet.nodes;
        initial-cluster-token = fleet.name;
        initial-cluster-state = "new";
        listen-client-urls = "http://0.0.0.0:2379";
        advertise-client-urls = "http://${addr node}:2379";
      } // settings.extraConfig;
    in
    {
      artifacts.etcd = pkgs.fetchzip {
        url = "https://github.com/etcd-io/etcd/releases/download/v${settings.version}/etcd-v${settings.version}-linux-arm64.tar.gz";
        inherit (settings) hash;
      };

      write_files = [
        { path = "/etc/etcd/etcd.yaml"; content = builtins.toJSON config + "\n"; }
        {
          path = "/etc/systemd/system/etcd.service";
          content = ''
            [Unit]
            Description=etcd
            Wants=network-online.target
            After=network-online.target
            RequiresMountsFor=/opt/roost/etcd ${dataDir}

            [Service]
            Type=notify
            User=etcd
            ExecStart=/opt/roost/etcd/etcd --config-file /etc/etcd/etcd.yaml
            Restart=on-failure
            RestartSec=2
            TimeoutStartSec=0
            LimitNOFILE=65536

            [Install]
            WantedBy=multi-user.target
          '';
        }
      ];

      runcmd = [
        "ln -sf /opt/roost/etcd/etcdctl /opt/roost/etcd/etcdutl /usr/local/bin/"
        "id etcd >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin etcd"
        # -R: a rebuilt node may give the user another id than the one that owns the data
        "mkdir -p ${dataDir} && chown -R etcd:etcd ${dataDir} && chmod 700 ${dataDir}"
        "systemctl daemon-reload"
        "systemctl enable --now --no-block etcd"
      ];

      # One member alone has no quorum.
      fleetReady = "/opt/roost/etcd/etcdctl endpoint health";

      notes = lib.optionalString (node.name == (builtins.head fleet.nodes).name) ''
        etcd ${settings.version}: ${toString (builtins.length fleet.nodes)} member(s)
          roost ${node.name} ssh -- etcdctl member list -w table
          from the Mac: http://$(roost ${node.name} ip):2379'';
    };
}
