# Kubernetes, set up by kubeadm. Nodes with the role "control" are control planes, or the first node if
# there are none, and every other node is a worker. Give control planes a data disk if you want to
# rebuild them: one that comes back empty can't rejoin.
#
# Each runtime, runtime class, CNI and GPU type is a file in the folder of that name, and a project can add its own
# with `components`. AGENTS.md describes what such a file returns.
{ lib, pkgs }:
let
  inherit (lib) mkOption types;
  opt = type: default: description: mkOption { inherit type default description; };
  anything = opt (types.attrsOf types.anything) { };
  util = import ../../lib/util.nix { inherit lib; };
  download = import ./download.nix { inherit pkgs; };

  builtinComponents = lib.genAttrs [ "runtime" "runtimeClass" "cni" "gpu" ] (kind:
    lib.mapAttrs' (file: _: lib.nameValuePair (lib.removeSuffix ".nix" file) (import ./${kind}/${file}))
      (builtins.readDir ./${kind}));
  componentType = opt (types.attrsOf types.raw) { };

  # These can't differ between roles.
  clusterSettings = [ "cni" "token" "certs" "clusterConfiguration" "initConfiguration" "kubeProxyConfiguration" ];
in
{
  settings = {
    version = opt types.str "1.37.4" "Kubernetes release.";
    hash = opt types.str "sha256-UCa9F7fgpfg5Vk2Ta9NevVghi4FxnwqTdSemu0Q3s7c=" "Hash of its programs and images.";
    runtime = opt types.str "containerd" "Container runtime.";
    runtimeClasses = opt (types.listOf types.str) [ ] "Extra OCI runtimes, each registered as a RuntimeClass of that name.";
    cni = opt types.str "flannel" "Pod network.";
    token = opt (types.strMatching "[a-z0-9]{6}\\.[a-z0-9]{16}") "roost0.roosttoken123456" "Token to join with. Not a secret: it ends up in the Nix store.";

    components = {
      runtime = componentType "Runtimes this project defines, by name.";
      runtimeClass = componentType "Runtime classes this project defines, by name.";
      cni = componentType "Pod networks this project defines, by name.";
      gpu = componentType "GPU types this project defines, by name.";
    };
    componentArgs = opt (types.attrsOf (types.attrsOf types.anything)) { } "Arguments for components, such as `containerd = { version = ...; hash = ...; }`.";

    clusterConfiguration = anything "Merged into kubeadm's ClusterConfiguration.";
    initConfiguration = anything "Merged into kubeadm's InitConfiguration.";
    joinConfiguration = anything "Merged into kubeadm's JoinConfiguration.";
    kubeletConfiguration = anything "Merged into the KubeletConfiguration.";
    kubeProxyConfiguration = anything "Merged into the KubeProxyConfiguration.";

    gpu = {
      type = opt types.str "none" "Kind of GPU: `none`, `fake` or `virtio`.";
      count = opt types.ints.positive 1 "GPUs per node. For `virtio`, how many pods can share the Mac's GPU.";
      resource = opt (types.strMatching "[a-z0-9.-]+/[A-Za-z0-9._-]+") "roost/gpu" "Name that pods request them by, such as \"nvidia.com/gpu\".";
    };

    certs = {
      validity = opt (types.nullOr types.str) null "Lifetime of certificates, such as \"1h\". null = one year.";
      caValidity = opt (types.nullOr types.str) null "Lifetime of the CAs. null = ten years.";
      algorithm = opt (types.nullOr types.str) null "Key type, such as \"ECDSA-P256\". null = RSA-2048.";
      kubeletServing = opt types.bool false "Let the cluster's CA sign the kubelets' serving certificates, and rotate them.";
    };
  };

  config = { node, fleet, settings }:
    let
      fail = msg: throw "roost: ${node.name}: kubeadm${msg}";
      members = lib.filter (n: n.settings ? kubeadm) fleet.nodes;
      controlRole = lib.filter (n: n.role == "control") members;
      controls = if controlRole != [ ] then controlRole else [ (builtins.head members) ];
      isControl = n: lib.any (c: c.name == n.name) controls;
      first = builtins.head controls;
      isFirst = node.name == first.name;
      cluster = first.settings.kubeadm;
      differing = lib.filter (k: settings.${k} != cluster.${k}) clusterSettings;
      endpoint = "${fleet.name}-api";

      available = kind: builtinComponents.${kind} // settings.components.${kind};
      component = kind: name: args:
        ((available kind).${name} or (fail ".${kind}: unknown '${name}' (available: ${toString (builtins.attrNames (available kind))})"))
          ({ inherit lib pkgs download node; kubernetesVersion = settings.version; } // args // settings.componentArgs.${name} or { });
      classes = lib.genAttrs settings.runtimeClasses (c: component "runtimeClass" c { });
      runtime = component "runtime" settings.runtime {
        classConfig = lib.concatStrings (lib.mapAttrsToList
          (name: c: "\n" + c.${settings.runtime} or (fail ".runtimeClasses: '${name}' doesn't support the runtime '${settings.runtime}'"))
          classes);
      };
      cni = component "cni" cluster.cni { inherit (clusterConfiguration.networking) podSubnet; };
      gpu = component "gpu" settings.gpu.type { inherit (settings.gpu) count resource; };
      parts = [ runtime cni gpu ] ++ builtins.attrValues classes;
      componentKeys = [ "artifacts" "service" "scope" "socket" "importImage" "manifest" ] ++ builtins.attrNames (available "runtime");
      cloudConfig = lib.foldl' util.mergeCloudConfig { } (map (p: removeAttrs p componentKeys) parts);
      artifacts = lib.foldl' (acc: p: acc // p.artifacts or { }) { inherit kubernetes; } parts;

      # pause gets a second name, so that a runtime's config doesn't depend on its version.
      kubernetes = download {
        name = "kubernetes-${settings.version}";
        inherit (settings) hash;
        script = ''
          for p in kubeadm kubelet kubectl; do
            fetch https://dl.k8s.io/release/v${settings.version}/bin/linux/arm64/$p > $out/bin/$p
          done
          chmod +x $out/bin/*
          fetch https://raw.githubusercontent.com/kubernetes/kubernetes/v${settings.version}/cmd/kubeadm/app/constants/constants.go > constants.go
          constant() { sed -nE "s/^\s*$1 += \"(.*)\"/\1/p" constants.go; }
          for p in kube-apiserver kube-controller-manager kube-scheduler; do
            image control registry.k8s.io/$p:v${settings.version}
          done
          image control registry.k8s.io/etcd:$(constant DefaultEtcdVersion)
          image node registry.k8s.io/kube-proxy:v${settings.version}
          image node registry.k8s.io/coredns/coredns:$(constant CoreDNSVersion)
          image node registry.k8s.io/pause:$(constant PauseVersion) --additional-tag registry.k8s.io/pause:roost
        '';
      };

      api = "kubeadm.k8s.io/v1beta4";
      nodeRegistration = {
        inherit (node) name;
        criSocket = runtime.socket;
        kubeletExtraArgs = [{ name = "node-ip"; value = node.addr; }]
          ++ lib.optional (settings.runtimeClasses != [ ]) {
          name = "node-labels";
          value = lib.concatMapStringsSep "," (c: "roost/${c}=true") settings.runtimeClasses;
        };
      } // lib.optionalAttrs (isControl node && lib.all isControl members) { taints = [ ]; };
      localAPIEndpoint.advertiseAddress = node.addr;
      certificateKey = builtins.hashString "sha256" settings.token;
      patches.directory = "/etc/roost/kubeadm/patches";

      clusterConfiguration = util.mergeCloudConfig
        ({
          apiVersion = api;
          kind = "ClusterConfiguration";
          clusterName = fleet.name;
          kubernetesVersion = "v${cluster.version}";
          controlPlaneEndpoint = "${endpoint}:6443";
          # kubeadm's default service range contains the private network, 10.100.0.0/16.
          networking = { podSubnet = "10.244.0.0/16"; serviceSubnet = "10.96.0.0/16"; };
          apiServer.certSANs = [ "127.0.0.1" ] ++ map (n: n.name) controls;
        } // lib.optionalAttrs (cluster.certs.validity != null) {
          certificateValidityPeriod = cluster.certs.validity;
          controllerManager.extraArgs = [{ name = "cluster-signing-duration"; value = cluster.certs.validity; }];
        } // lib.optionalAttrs (cluster.certs.caValidity != null) {
          caCertificateValidityPeriod = cluster.certs.caValidity;
        } // lib.optionalAttrs (cluster.certs.algorithm != null) {
          encryptionAlgorithm = cluster.certs.algorithm;
        })
        cluster.clusterConfiguration;

      initDocuments = [
        clusterConfiguration
        (util.mergeCloudConfig
          {
            apiVersion = api;
            kind = "InitConfiguration";
            bootstrapTokens = [{ inherit (settings) token; ttl = "0s"; }];
            inherit nodeRegistration localAPIEndpoint certificateKey patches;
          }
          settings.initConfiguration)
        ({ apiVersion = "kubeproxy.config.k8s.io/v1alpha1"; kind = "KubeProxyConfiguration"; } // settings.kubeProxyConfiguration)
      ];
      joinDocuments = [
        (util.mergeCloudConfig
          ({
            apiVersion = api;
            kind = "JoinConfiguration";
            discovery.bootstrapToken = {
              inherit (settings) token;
              apiServerEndpoint = "${endpoint}:6443";
              unsafeSkipCAVerification = true;
            };
            inherit nodeRegistration patches;
          } // lib.optionalAttrs (isControl node) { controlPlane = { inherit localAPIEndpoint certificateKey; }; })
          settings.joinConfiguration)
      ];

      runtimeClassObjects = map
        (c: {
          apiVersion = "node.k8s.io/v1";
          kind = "RuntimeClass";
          metadata.name = c;
          handler = c;
          scheduling.nodeSelector."roost/${c}" = "true";
        })
        (lib.unique (lib.concatMap (n: n.settings.kubeadm.runtimeClasses) members));

      setupScript = ''
        #!/bin/bash
        set -euo pipefail
        export KUBECONFIG=/etc/kubernetes/admin.conf
      '' + lib.optionalString (node.data.size > 0) ''
        for d in /etc/kubernetes /var/lib/etcd /var/lib/kubelet; do
          mkdir -p ${node.data.mount}/kubeadm$d $d
          mountpoint -q $d || mount --bind ${node.data.mount}/kubeadm$d $d
        done
      '' + ''

        mkdir -p /var/lib/roost/images
        shopt -s nullglob
        for tar in /opt/roost/{${lib.concatStringsSep "," (builtins.attrNames artifacts)},}/images/{node,${lib.optionalString (isControl node) "control"}}/*.tar; do
          imported=/var/lib/roost/images/$(basename $tar)
          [ -e $imported ] || { ${runtime.importImage} $tar && touch $imported; }
        done

        if [ ! -e /etc/kubernetes/roost-done ]; then
          # An earlier attempt was interrupted.
          [ -z "$(echo /etc/kubernetes/*.conf)" ] || kubeadm reset --force
      '' + (if isFirst then ''
        kubeadm init --upload-certs --config /etc/roost/kubeadm/config.yaml
        # Kubernetes would delete the shared certificates after two hours, and later control planes need them.
        kubectl -n kube-system patch secret kubeadm-certs --type json -p '[{"op":"remove","path":"/metadata/ownerReferences"}]'
        ${lib.optionalString (cni.manifest != null) "kubectl apply --server-side -f /opt/roost/cluster/cni.yaml"}
        ${lib.optionalString (runtimeClassObjects != [ ]) "kubectl apply -f /etc/roost/kubeadm/runtime-classes.json"}
      '' else ''
        kubeadm join --config /etc/roost/kubeadm/config.yaml
      '') + ''
          touch /etc/kubernetes/roost-done
        fi
        systemctl start kubelet
      '';

      kubectl = "kubectl --kubeconfig /etc/kubernetes/admin.conf";
      countNodes = pattern: ''test "$(${kubectl} get nodes --no-headers | grep -cw '${pattern}')" -eq ${toString (builtins.length members)}'';
      gpusReady = n:
        let
          inherit (n.settings.kubeadm.gpu) count resource;
          path = "{.status.allocatable.${lib.replaceStrings [ "." ] [ "\\." ] resource}}";
        in
        ''test "$(${kubectl} get node ${n.name} -o jsonpath='${path}')" = ${toString count}'';

      unit = { path, description, after, service }: {
        path = "/etc/systemd/system/${path}";
        content = ''
          [Unit]
          Description=${description}
          Wants=network-online.target
          After=network-online.target ${after}
          ConditionPathExists=!/run/roost-restart
          RequiresMountsFor=/opt/roost/kubernetes ${lib.optionalString (node.data.size > 0) node.data.mount}

          [Service]
          ${service}
          [Install]
          WantedBy=multi-user.target
        '';
      };
    in
    if node.addr == null then fail ": the VM needs a fixed address. Make it a fleet, which can have a single node, or set `ip`"
    else if differing != [ ] then fail ".${builtins.head differing}: must be the same on every node, so set it on the fleet"
    else util.mergeCloudConfig cloudConfig {
      artifacts = artifacts // lib.optionalAttrs (isFirst && cni.manifest != null) {
        cluster = pkgs.runCommand "kubeadm-cluster" { } "mkdir $out; cp ${cni.manifest} $out/cni.yaml";
      };

      write_files = [
        { path = "/etc/modules-load.d/kubeadm.conf"; content = "br_netfilter\noverlay\n"; }
        { path = "/etc/sysctl.d/90-kubeadm.conf"; content = "net.ipv4.ip_forward = 1\nnet.bridge.bridge-nf-call-iptables = 1\n"; }
        # Containers get this long to stop when the VM shuts down. An API server would take over a minute.
        { path = "/etc/systemd/system/${runtime.scope}-.scope.d/timeout.conf"; content = "[Scope]\nTimeoutStopSec=10\n"; }
        { path = "/etc/crictl.yaml"; content = "runtime-endpoint: ${runtime.socket}\n"; }
        {
          path = "/etc/hosts";
          append = true;
          # Programs try the addresses in order, so a control plane uses its own API server.
          content = lib.concatMapStrings (n: "${n.addr} ${endpoint}\n")
            (lib.optional (isControl node) node ++ lib.filter (n: n.name != node.name) controls);
        }
        {
          path = "/etc/roost/kubeadm/config.yaml";
          permissions = "0600";
          content = lib.concatMapStringsSep "---\n" (d: builtins.toJSON d + "\n") (if isFirst then initDocuments else joinDocuments);
        }
        {
          path = "/etc/roost/kubeadm/patches/kubeletconfiguration+merge.json";
          content = builtins.toJSON ({ serverTLSBootstrap = cluster.certs.kubeletServing; } // settings.kubeletConfiguration) + "\n";
        }
        { path = "/usr/local/sbin/roost-kubeadm"; permissions = "0755"; content = setupScript; }
        (unit {
          path = "roost-kubeadm.service";
          description = "Set up Kubernetes";
          after = "${runtime.service}.service";
          service = ''
            Type=oneshot
            RemainAfterExit=yes
            ExecStart=/usr/local/sbin/roost-kubeadm
            Restart=on-failure
            RestartSec=5
          '';
        })
        # roost-kubeadm starts it, so it isn't enabled.
        (unit {
          path = "kubelet.service";
          description = "kubelet";
          after = "${runtime.service}.service";
          service = ''
            EnvironmentFile=-/var/lib/kubelet/kubeadm-flags.env
            ExecStart=/usr/local/bin/kubelet --bootstrap-kubeconfig=/etc/kubernetes/bootstrap-kubelet.conf --kubeconfig=/etc/kubernetes/kubelet.conf --config=/var/lib/kubelet/config.yaml $KUBELET_KUBEADM_ARGS
            Restart=always
            RestartSec=5
          '';
        })
      ] ++ lib.optional (isControl node) {
        path = "/usr/local/sbin/roost-renew-certs";
        permissions = "0755";
        content = ''
          #!/bin/bash
          set -euo pipefail
          kubeadm certs renew all
          # The control plane reads most certificates only when it starts. The kubelet starts it again.
          crictl ps -q --name '^(etcd|kube-apiserver|kube-controller-manager|kube-scheduler)$' | xargs crictl stop
        '';
      } ++ lib.optionals (isControl node && cluster.certs.kubeletServing) [
        {
          # Kubernetes signs these requests, but leaves approving them to the administrator.
          path = "/usr/local/sbin/roost-approve-certs";
          permissions = "0755";
          content = ''
            #!/bin/bash
            export KUBECONFIG=/etc/kubernetes/admin.conf
            while sleep 5; do
              kubectl get csr --field-selector spec.signerName=kubernetes.io/kubelet-serving \
                -o go-template='{{range .items}}{{if not .status.conditions}}{{.metadata.name}} {{end}}{{end}}' |
                xargs -r kubectl certificate approve
            done
          '';
        }
        (unit {
          path = "roost-approve-certs.service";
          description = "Approve the serving certificates of kubelets";
          after = "roost-kubeadm.service";
          service = ''
            ExecStart=/usr/local/sbin/roost-approve-certs
            Restart=always
          '';
        })
      ] ++ lib.optional (isFirst && runtimeClassObjects != [ ]) {
        path = "/etc/roost/kubeadm/runtime-classes.json";
        content = builtins.toJSON { apiVersion = "v1"; kind = "List"; items = runtimeClassObjects; } + "\n";
      };

      runcmd = [
        "for a in ${toString (builtins.attrNames artifacts)}; do [ ! -d /opt/roost/$a/bin ] || ln -sf /opt/roost/$a/bin/* /usr/local/bin/; done"
        # Pod networks add their own programs to this folder.
        "mkdir -p /opt/cni/bin && cp /opt/roost/${settings.runtime}/cni/* /opt/cni/bin/"
        "systemctl restart systemd-modules-load && sysctl -q --system"
        "systemctl daemon-reload"
      ] ++ lib.optional (isControl node) "mkdir -p /root/.kube && ln -sf /etc/kubernetes/admin.conf /root/.kube/config" ++ [
        "systemctl enable --now ${runtime.service}"
        # --no-block: a node that joins waits for the first one, and cloud-init shouldn't.
        "systemctl enable --now --no-block roost-kubeadm"
      ] ++ lib.optional (isControl node && cluster.certs.kubeletServing) "systemctl enable --now --no-block roost-approve-certs";

      kubeconfig = if isControl node then "/etc/kubernetes/admin.conf" else null;
      ready = lib.optionals isFirst [
        "systemctl is-active roost-kubeadm"
        "${kubectl} get --raw /readyz"
      ];
      fleetReady = [ "systemctl is-active roost-kubeadm" "curl -sf http://127.0.0.1:10248/healthz" ]
        ++ lib.optional (isControl node) "curl -skf https://127.0.0.1:6443/livez"
        ++ lib.optional cluster.certs.kubeletServing "test -e /var/lib/kubelet/pki/kubelet-server-current.pem"
        ++ lib.optionals isFirst (
        map gpusReady (lib.filter (n: n.settings.kubeadm.gpu.type != "none") members)
        ++ (if cni.manifest == null then [ (countNodes "Ready\\|NotReady") ] else [
          (countNodes "Ready")
          "${kubectl} -n kube-system rollout status deployment/coredns --timeout=5s"
        ])
      );

      notes = lib.optionalString isFirst ''
        Kubernetes ${settings.version}: ${toString (builtins.length controls)} control plane(s), ${toString (builtins.length members - builtins.length controls)} worker(s), ${settings.runtime}, ${cluster.cni}
          roost ${node.name} kubeconfig > kubeconfig
          KUBECONFIG=$PWD/kubeconfig kubectl get nodes'';
    };
}
