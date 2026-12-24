# An OpenSearch cluster of all nodes, with the security plugin off. Give each node at least 2 GiB.
{ lib, pkgs }:
let inherit (lib) mkOption types; in
{
  settings = {
    version = mkOption { type = types.str; default = "3.9.0"; description = "OpenSearch release."; };
    hash = mkOption { type = types.str; default = "sha256-13/UlL9bJoVEQRNn9LLZckvSBcVLNt/QGjSO172QklQ="; description = "Hash of the unpacked release."; };
    nodeRoles = mkOption { type = types.listOf types.str; default = [ "cluster_manager" "data" "ingest" ]; description = "node.roles. Set it per role to split them up."; };
    heap = mkOption { type = types.nullOr types.str; default = null; example = "1g"; description = "JVM heap. null = half of the VM's memory."; };
    extraConfig = mkOption { type = types.attrsOf types.anything; default = { }; description = "Extra opensearch.yml keys."; };
  };

  config = { node, fleet, settings }:
    let
      managers = lib.filter (n: lib.elem "cluster_manager" n.settings.opensearch.nodeRoles) fleet.nodes;
      count = builtins.length fleet.nodes;
      heap = if settings.heap != null then settings.heap else "${toString (node.memory / 2)}m";
      dataDir = if node.data.size > 0 then "${node.data.mount}/opensearch" else "/var/lib/opensearch";
      runDir = "/var/lib/opensearch-run";

      config = {
        "cluster.name" = fleet.name;
        "node.name" = node.name;
        "node.roles" = settings.nodeRoles;
        "path.data" = dataDir;
        "path.logs" = "/var/log/opensearch";
        "network.bind_host" = "0.0.0.0";
        "plugins.security.disabled" = true;
      } // (if count == 1 then {
        "discovery.type" = "single-node";
        "network.publish_host" = "127.0.0.1";
      } else {
        "network.publish_host" = node.addr;
        "discovery.seed_hosts" = map (n: n.addr) managers;
        "cluster.initial_cluster_manager_nodes" = map (n: n.name) managers;
      }) // settings.extraConfig;
    in
    assert lib.assertMsg (managers != [ ]) "opensearch: ${fleet.name} has no node with the cluster_manager role";
    {
      artifacts.opensearch = pkgs.fetchzip {
        url = "https://artifacts.opensearch.org/releases/bundle/opensearch/${settings.version}/opensearch-${settings.version}-linux-arm64.tar.gz";
        inherit (settings) hash;
      };

      write_files = [
        { path = "/etc/roost/opensearch.yml"; content = builtins.toJSON config + "\n"; }
        {
          path = "/etc/systemd/system/opensearch.service";
          content = ''
            [Unit]
            Description=OpenSearch
            Wants=network-online.target
            After=network-online.target
            RequiresMountsFor=/opt/roost/opensearch ${dataDir}

            [Service]
            User=opensearch
            WorkingDirectory=${runDir}
            Environment=OPENSEARCH_HOME=/opt/roost/opensearch
            Environment=OPENSEARCH_PATH_CONF=/etc/opensearch
            Environment=OPENSEARCH_TMPDIR=${runDir}/tmp
            Environment="OPENSEARCH_JAVA_OPTS=-Xms${heap} -Xmx${heap}"
            ExecStartPre=+/sbin/sysctl -q -w vm.max_map_count=1048576
            ExecStart=/opt/roost/opensearch/bin/opensearch
            Restart=on-failure
            RestartSec=5
            LimitNOFILE=65535
            LimitNPROC=4096

            [Install]
            WantedBy=multi-user.target
          '';
        }
      ];

      # The release is shared read-only from the Mac, so config, logs and data live elsewhere.
      runcmd = [
        "id opensearch >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin opensearch"
        "mkdir -p /etc/opensearch ${dataDir} /var/log/opensearch ${runDir}/logs ${runDir}/tmp"
        "cp -r /opt/roost/opensearch/config/. /etc/opensearch/ && chmod -R u+w /etc/opensearch"
        "cp /etc/roost/opensearch.yml /etc/opensearch/opensearch.yml"
        "sed -i -e 's|=data$|=${runDir}|' -e 's|logs/|/var/log/opensearch/|g' /etc/opensearch/jvm.options"
        "chown -R opensearch:opensearch /etc/opensearch ${dataDir} /var/log/opensearch ${runDir}"
        "systemctl daemon-reload"
        "systemctl enable --now opensearch"
      ];

      # One node of several can't form a cluster.
      fleetReady = ''curl -sf "http://127.0.0.1:9200/_cluster/health?wait_for_nodes=${toString count}&timeout=2s" | grep -q '"timed_out":false' '';

      notes = lib.optionalString (node.name == (builtins.head fleet.nodes).name) ''
        OpenSearch ${settings.version}: ${toString count} node(s)
          curl "http://$(roost ${node.name} ip):9200/_cat/nodes?v"'';
    };
}
