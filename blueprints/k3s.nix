# k3s. Nodes with the role "agent" are agents; every other node is a server. With several servers,
# etcd replaces SQLite.
{ lib, pkgs }:
let
  inherit (lib) mkOption types;
  release = version: file: "https://github.com/k3s-io/k3s/releases/download/${lib.escapeURL version}/${file}";
in
{
  settings = {
    version = mkOption { type = types.str; default = "v1.37.4+k3s1"; description = "k3s release."; };
    hash = mkOption { type = types.str; default = "sha256-AbNmF7mVxPeWBypxHFLrgmMctzQODeB4hLgP9hJRGPA="; description = "Hash of k3s-arm64."; };
    imagesHash = mkOption { type = types.str; default = "sha256-SqROKS1/HMO1XZ8Zc97kESMCkVpD9lwzbtmuPKAhEgo="; description = "Hash of k3s-airgap-images-arm64.tar.zst."; };
    token = mkOption { type = types.str; default = "roost"; description = "Cluster token. Not a secret: it ends up in the Nix store."; };
    extraConfig = mkOption { type = types.attrsOf types.anything; default = { }; description = "Extra /etc/rancher/k3s/config.yaml keys."; };
  };

  config = { node, fleet, settings }:
    let
      isAgent = n: n.role == "agent";
      servers = lib.filter (n: !isAgent n) fleet.nodes;
      first = builtins.head servers;
      isFirst = node.name == first.name;
      service = if isAgent node then "k3s-agent" else "k3s";
      dataDir = if node.data.size > 0 then "${node.data.mount}/k3s" else "/var/lib/rancher/k3s";

      config = {
        inherit (settings) token;
        data-dir = dataDir;
      } // lib.optionalAttrs (node.privateIp != null) {
        node-ip = node.privateIp;
        flannel-iface = "private";
      } // lib.optionalAttrs (!isFirst) {
        server = "https://${first.addr}:6443";
      } // lib.optionalAttrs (!isAgent node) {
        # The name that `roost <node> kubeconfig` checks the certificate against.
        tls-san = [ node.name ];
        write-kubeconfig-mode = "0644";
      } // lib.optionalAttrs (!isAgent node && node.privateIp != null) {
        advertise-address = node.privateIp;
      } // lib.optionalAttrs (isFirst && builtins.length servers > 1) {
        cluster-init = true;
      } // settings.extraConfig;
    in
    assert lib.assertMsg (servers != [ ]) "k3s: ${fleet.name} has no server (every role except 'agent' is one)";
    {
      # The images come along, so nodes pull nothing from Docker Hub to start.
      artifacts.k3s = pkgs.runCommand "k3s-${lib.replaceStrings [ "+" ] [ "-" ] settings.version}" { } ''
        mkdir -p $out/images
        install -m 0755 ${pkgs.fetchurl { url = release settings.version "k3s-arm64"; inherit (settings) hash; }} $out/k3s
        cp ${pkgs.fetchurl { url = release settings.version "k3s-airgap-images-arm64.tar.zst"; hash = settings.imagesHash; }} $out/images/k3s-airgap-images-arm64.tar.zst
      '';

      write_files = [
        { path = "/etc/rancher/k3s/config.yaml"; content = builtins.toJSON config + "\n"; permissions = "0600"; }
        {
          # k3s makes up a password per node and rejects a known node that comes back with another one,
          # which is what a rebuild would look like. So derive it instead.
          path = "/etc/rancher/node/password";
          content = builtins.substring 0 32 (builtins.hashString "sha256" "${settings.token}/${node.name}") + "\n";
          permissions = "0600";
        }
        {
          path = "/etc/systemd/system/${service}.service";
          content = ''
            [Unit]
            Description=k3s ${if isAgent node then "agent" else "server"}
            Wants=network-online.target
            After=network-online.target
            RequiresMountsFor=/opt/roost/k3s ${dataDir}

            [Service]
            Type=${if isAgent node then "exec" else "notify"}
            ExecStartPre=-/sbin/modprobe br_netfilter
            ExecStartPre=-/sbin/modprobe overlay
            ExecStart=/usr/local/bin/k3s ${if isAgent node then "agent" else "server"}
            KillMode=process
            Delegate=yes
            LimitNOFILE=1048576
            LimitNPROC=infinity
            LimitCORE=infinity
            TasksMax=infinity
            TimeoutStartSec=0
            Restart=always
            RestartSec=5s

            [Install]
            WantedBy=multi-user.target
          '';
        }
      ];

      runcmd = [
        "for t in k3s kubectl crictl ctr; do ln -sf /opt/roost/k3s/k3s /usr/local/bin/$t; done"
        "mkdir -p ${dataDir}/agent/images && ln -sf /opt/roost/k3s/images/* ${dataDir}/agent/images/"
        "systemctl daemon-reload"
        # --no-block: a node that joins waits for the first server, and cloud-init shouldn't.
        "systemctl enable --now --no-block ${service}"
      ];

      kubeconfig = if isAgent node then null else "/etc/rancher/k3s/k3s.yaml";
      ready = lib.optional isFirst "k3s kubectl get --raw /readyz";
      # The kubelet check is for restarts: the API still reports a node as Ready for a while after it stops.
      fleetReady = [ "curl -sf http://127.0.0.1:10248/healthz" ] ++ lib.optionals isFirst [
        ''test "$(k3s kubectl get nodes --no-headers | grep -cw Ready)" -eq ${toString (builtins.length fleet.nodes)}''
        "k3s kubectl -n kube-system rollout status deployment/coredns --timeout=5s"
      ];

      notes = lib.optionalString isFirst ''
        k3s ${settings.version}: ${toString (builtins.length servers)} server(s), ${toString (builtins.length fleet.nodes - builtins.length servers)} agent(s)
          roost ${node.name} kubeconfig > kubeconfig
          KUBECONFIG=$PWD/kubeconfig kubectl get nodes'';
    };
}
