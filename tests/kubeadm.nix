# One test per option of the kubeadm blueprint: nix run .#tests.kubeadm-<name>
{ lib, pkgs, mkTest }:
let
  # One web server per node, all behind one service.
  web = pkgs.writeText "web.json" (builtins.toJSON {
    apiVersion = "v1";
    kind = "List";
    items = [
      {
        apiVersion = "apps/v1";
        kind = "DaemonSet";
        metadata.name = "web";
        spec = {
          selector.matchLabels.app = "web";
          template = {
            metadata.labels.app = "web";
            spec = {
              tolerations = [{ operator = "Exists"; }];
              terminationGracePeriodSeconds = 1;
              containers = [{
                name = "web";
                image = "registry.k8s.io/e2e-test-images/agnhost:2.53";
                args = [ "netexec" "--http-port=8080" ];
                readinessProbe.httpGet = { path = "/healthz"; port = 8080; };
              }];
            };
          };
        };
      }
      { apiVersion = "v1"; kind = "Service"; metadata.name = "web"; spec = { selector.app = "web"; ports = [{ port = 80; targetPort = 8080; }]; }; }
    ];
  });

  prelude = ''
    start_all()
    control = nodes.get("k8s-control-1") or nodes["k8s-1"]
    env = {"KUBECONFIG": control.kubeconfig()}

    def kubectl(command, **options):
        return host.succeed(f"kubectl {command}", env=env, **options)

    def eventually(command):
        return host.wait_until_succeeds(f"kubectl {command}", env=env, timeout=240)

    def check_network():
        # Start with new pods, because the API still shows the old addresses right after a restart.
        kubectl("delete daemonset web --ignore-not-found")
        kubectl("apply -f ${web}")
        eventually("rollout status daemonset/web --timeout=5s")
        pods = kubectl("get pods -l app=web --no-headers -o custom-columns=:metadata.name,:status.podIP").splitlines()
        assert len(pods) == len(nodes), f"{len(pods)} pods on {len(nodes)} nodes"
        for name in [pod.split()[0] for pod in pods]:
            for address in [pod.split()[1] for pod in pods]:
                eventually(f"exec {name} -- curl -sf -m 5 http://{address}:8080/hostname")
            eventually(f"exec {name} -- curl -sf -m 5 http://web.default.svc.cluster.local/hostname")

  '';

  runtimeClassPod = name: pkgs.writeText "${name}.json" (builtins.toJSON {
    apiVersion = "v1";
    kind = "Pod";
    metadata.name = name;
    spec = {
      runtimeClassName = name;
      tolerations = [{ operator = "Exists"; }];
      containers = [{ inherit name; image = "registry.k8s.io/e2e-test-images/agnhost:2.53"; args = [ "pause" ]; }];
    };
  });
  checkRuntimeClasses = node: ''
    with subtest("runtime classes"):
        kubectl("apply -f ${runtimeClassPod "gvisor"} -f ${runtimeClassPod "crun"}")
        eventually("wait --for=condition=Ready pod/gvisor pod/crun --timeout=5s")
        assert "gVisor" in kubectl("exec gvisor -- dmesg")
        assert "gVisor" not in kubectl("exec crun -- cat /proc/version")
        for pod in ["gvisor", "crun"]:
            assert kubectl(f"get pod {pod} -o jsonpath={{.spec.nodeName}}").strip() == "${node}"
            assert "ok" in kubectl(f"exec {pod} -- sh -c 'curl -sfk https://kubernetes.default/livez'")
  '';

  gpuPod = name: resource: pkgs.writeText "${name}.json" (builtins.toJSON {
    apiVersion = "v1";
    kind = "Pod";
    metadata = { inherit name; };
    spec = {
      terminationGracePeriodSeconds = 1;
      containers = [{
        inherit name;
        image = "registry.k8s.io/e2e-test-images/agnhost:2.53";
        args = [ "pause" ];
        resources.limits.${resource} = 1;
      }];
    };
  });

  # Ready once Vulkan works in it.
  vulkanPod = name: pkgs.writeText "${name}.json" (builtins.toJSON {
    apiVersion = "v1";
    kind = "Pod";
    metadata = { inherit name; };
    spec = {
      terminationGracePeriodSeconds = 1;
      containers = [{
        inherit name;
        image = "docker.io/library/ubuntu:26.04";
        command = [ "sh" "-c" "apt-get update && apt-get install -y --no-install-recommends mesa-vulkan-drivers vulkan-tools && exec sleep infinity" ];
        readinessProbe = { exec.command = [ "sh" "-c" "vulkaninfo --summary | grep Venus" ]; timeoutSeconds = 10; };
        resources.limits."roost/gpu" = 1;
      }];
    };
  });

  denyAll = pkgs.writeText "deny-all.json" (builtins.toJSON {
    apiVersion = "networking.k8s.io/v1";
    kind = "NetworkPolicy";
    metadata.name = "deny-all";
    spec = { podSelector = { }; policyTypes = [ "Ingress" ]; };
  });
  networkPolicy = cni: {
    fleet = lib.recursiveUpdate oneWorker { cpus = 2; roles.worker.memory = 2048; kubeadm.cni = cni; };
    script = ''
      with subtest("pods reach each other, services and DNS"):
          check_network()
      with subtest("network policies are enforced"):
          pod = kubectl("get pods -l app=web -o name").split()[0]
          kubectl("apply -f ${denyAll}")
          eventually(f"exec {pod} -- sh -c '! curl -sf -m 2 http://web'")
          kubectl("delete -f ${denyAll}")
          eventually(f"exec {pod} -- curl -sf -m 2 http://web")
    '';
  };

  test = name: { fleet, script }: mkTest {
    name = "kubeadm-${name}";
    project.fleets.k8s = lib.recursiveUpdate { blueprints = [ "kubeadm" ]; } fleet;
    hostPackages = [ pkgs.kubectl pkgs.openssl ];
    testScript = prelude + script;
  };
  oneWorker = { roles.control = { }; roles.worker = { memory = 1024; }; };
in
lib.mapAttrs' (name: t: lib.nameValuePair "kubeadm-${name}" (test name t)) {
  flannel = {
    fleet = oneWorker;
    script = ''
      with subtest("pods reach each other, services and DNS"):
          check_network()
      with subtest("a worker comes back after a restart"):
          k8s_worker_1.stop()
          k8s_worker_1.start()
          eventually("wait --for=condition=Ready node/k8s-worker-1 --timeout=5s")
          check_network()
    '';
  };

  calico = networkPolicy "calico";
  cilium = networkPolicy "cilium";

  no-cni = {
    fleet = lib.recursiveUpdate oneWorker { kubeadm.cni = "none"; };
    script = ''
      assert kubectl("get nodes --no-headers").split().count("NotReady") == 2
    '';
  };

  runtime-classes = {
    fleet = lib.recursiveUpdate oneWorker { roles.worker.kubeadm.runtimeClasses = [ "gvisor" "crun" ]; };
    script = checkRuntimeClasses "k8s-worker-1";
  };

  # The control plane and one worker use CRI-O, next to a worker with containerd.
  crio = {
    fleet = {
      roles.control.kubeadm = { runtime = "crio"; runtimeClasses = [ "gvisor" "crun" ]; };
      roles.crio = { memory = 1024; kubeadm.runtime = "crio"; };
      roles.containerd.memory = 1024;
    };
    script = ''
      runtimes = kubectl("get nodes -o custom-columns=:.status.nodeInfo.containerRuntimeVersion")
      assert (runtimes.count("cri-o://"), runtimes.count("containerd://")) == (2, 1), runtimes
      with subtest("pods reach each other, services and DNS"):
          check_network()
    '' + checkRuntimeClasses "k8s-control-1";
  };

  # Two workers with GPUs of different names, next to a control plane without any.
  gpu = {
    fleet = {
      roles.control = { };
      roles.fake = { memory = 1024; kubeadm.gpu = { type = "fake"; count = 2; }; };
      roles.nvidia = { memory = 1024; kubeadm.runtime = "crio"; kubeadm.gpu = { type = "fake"; resource = "nvidia.com/gpu"; }; };
    };
    script = ''
      with subtest("each pod gets its own GPU"):
          kubectl("apply -f ${gpuPod "one" "roost/gpu"} -f ${gpuPod "two" "roost/gpu"} -f ${gpuPod "nvidia" "nvidia.com/gpu"}")
          eventually("wait --for=condition=Ready pod/one pod/two pod/nvidia --timeout=5s")
          devices = [kubectl(f"exec {pod} -- sh -c 'ls /dev/fake-gpu*'").strip() for pod in ["one", "two", "nvidia"]]
          assert sorted(devices[:2]) == ["/dev/fake-gpu0", "/dev/fake-gpu1"], devices
          assert devices[2] == "/dev/fake-gpu0", devices
          kubectl("exec one -- sh -c 'echo test > /dev/fake-gpu*'")
      with subtest("a pod waits until a GPU is free"):
          kubectl("apply -f ${gpuPod "three" "roost/gpu"}")
          eventually("get pod three -o jsonpath='{.status.conditions[*].message}' | grep 'Insufficient roost/gpu'")
          kubectl("delete pod one")
          eventually("wait --for=condition=Ready pod/three --timeout=5s")
      with subtest("GPUs come back after a kubelet restart and a reboot"):
          k8s_fake_1.succeed("systemctl restart kubelet")
          k8s_fake_1.wait_for_unit("device-plugin")
          eventually("get node k8s-fake-1 -o jsonpath='{.status.allocatable.roost/gpu}' | grep -x 2")
          k8s_fake_1.stop()
          k8s_fake_1.start()
          kubectl("delete pod --all")
          eventually("get node k8s-fake-1 -o jsonpath='{.status.allocatable.roost/gpu}' | grep -x 2")
          kubectl("apply -f ${gpuPod "again" "roost/gpu"}")
          eventually("wait --for=condition=Ready pod/again --timeout=5s")
    '';
  };

  # Two pods compute on the Mac's GPU at once, also as an ordinary user.
  gpu-virtio = {
    fleet = lib.recursiveUpdate oneWorker { roles.worker = { memory = 2048; kubeadm.gpu = { type = "virtio"; count = 2; }; }; };
    script = ''
      kubectl("apply -f ${vulkanPod "one"} -f ${vulkanPod "two"}")
      eventually("wait --for=condition=Ready pod/one pod/two --timeout=5s")
      for pod in ["one", "two"]:
          assert "Virtio-GPU Venus" in kubectl(f"exec {pod} -- setpriv --reuid 1000 --clear-groups vulkaninfo --summary")
      with subtest("the GPU comes back after a reboot"):
          k8s_worker_1.stop()
          k8s_worker_1.start()
          kubectl("delete pod --all")
          eventually("get node k8s-worker-1 -o jsonpath='{.status.allocatable.roost/gpu}' | grep -x 2")
          kubectl("apply -f ${vulkanPod "again"}")
          eventually("wait --for=condition=Ready pod/again --timeout=5s")
    '';
  };

  # Everything that a project can pass through or add itself, on a single node.
  custom = {
    fleet.kubeadm = {
      components.runtimeClass.mine = _: {
        containerd = ''
          [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.mine]
          runtime_type = 'io.containerd.runc.v2'
          options.SystemdCgroup = true
        '';
      };
      runtimeClasses = [ "mine" ];
      components.cni.mine = import ../blueprints/kubeadm/cni/flannel.nix;
      cni = "mine";
      clusterConfiguration = {
        networking.podSubnet = "10.50.0.0/16";
        apiServer.extraArgs = [{ name = "profiling"; value = "false"; }];
      };
      initConfiguration.nodeRegistration.kubeletExtraArgs = [{ name = "v"; value = "3"; }];
      kubeletConfiguration.maxPods = 50;
      kubeProxyConfiguration.mode = "nftables";
    };
    script = ''
      check_network()
      assert kubectl("get pods -l app=web -o jsonpath={.items[0].status.podIP}").startswith("10.50.")
      kubectl("apply -f ${runtimeClassPod "mine"}")
      eventually("wait --for=condition=Ready pod/mine --timeout=5s")
      assert kubectl("get node k8s-1 -o jsonpath={.status.capacity.pods}").strip() == "50"
      k8s_1.succeed("grep -- --profiling=false /etc/kubernetes/manifests/kube-apiserver.yaml")
      k8s_1.succeed("pgrep -af 'kubelet.*--v=3'")
      k8s_1.succeed("nft list table ip kube-proxy")
    '';
  };

  certs = {
    fleet = lib.recursiveUpdate oneWorker {
      kubeadm.certs = { validity = "3m"; caValidity = "48h"; algorithm = "ECDSA-P256"; kubeletServing = true; };
    };
    script = ''
      ca = "/etc/kubernetes/pki/ca.crt"
      apiserver = "openssl s_client -connect localhost:6443 </dev/null 2>/dev/null | openssl x509 -noout"
      kubelet = "openssl s_client -connect k8s-worker-1:10250 </dev/null 2>/dev/null | openssl x509 -noout"
      kubelet_client = "openssl x509 -noout -in /var/lib/kubelet/pki/kubelet-client-current.pem"

      with subtest("lifetimes and key type"):
          control.succeed(f"openssl x509 -in {ca} -noout -checkend $((47 * 3600))")
          control.fail(f"openssl x509 -in {ca} -noout -checkend $((49 * 3600))")
          control.succeed(f"openssl x509 -in {ca} -noout -text | grep prime256v1")
          control.fail(f"{apiserver} -checkend 180")
      with subtest("the cluster's CA signed the kubelet's serving certificate"):
          control.succeed(f"openssl s_client -connect k8s-worker-1:10250 -CAfile {ca} -verify_return_error </dev/null")

      before = control.succeed(f"{apiserver} -serial"), control.succeed(f"{kubelet} -serial"), k8s_worker_1.succeed(f"{kubelet_client} -serial")
      with subtest("renew the control plane's certificates"):
          control.succeed("roost-renew-certs")
          control.wait_until_succeeds("kubectl get --raw /readyz")
          assert control.succeed(f"{apiserver} -serial") != before[0]
      with subtest("kubelets rotate their own certificates"):
          k8s_worker_1.wait_until_succeeds(f"test \"$({kubelet_client} -serial)\" != {before[2].strip()}", timeout=240)
          control.wait_until_succeeds(f"test \"$({kubelet} -serial)\" != {before[1].strip()}", timeout=240)
      with subtest("the old kubeconfig expires, and the cluster still works"):
          host.wait_until_succeeds("! kubectl get nodes", env=env, timeout=240)
          control.succeed("roost-renew-certs")
          control.wait_until_succeeds("kubectl get --raw /readyz")
          env["KUBECONFIG"] = control.kubeconfig()
          eventually("wait --for=condition=Ready node --all --timeout=5s")
          check_network()
    '';
  };

  ha = {
    fleet = { roles.control.count = 3; roles.worker.memory = 1024; };
    script = ''
      with subtest("three control planes"):
          members = "-n kube-system exec etcd-k8s-control-2 -- etcdctl --cacert /etc/kubernetes/pki/etcd/ca.crt --cert /etc/kubernetes/pki/etcd/peer.crt --key /etc/kubernetes/pki/etcd/peer.key member list"
          assert kubectl(members).count("started") == 3
          check_network()
      with subtest("the cluster works without the first one"):
          k8s_control_1.stop()
          env["KUBECONFIG"] = k8s_control_2.kubeconfig()
          eventually("wait --for=condition=Ready=Unknown node/k8s-control-1 --timeout=5s")
          eventually("wait --for=condition=Ready node/k8s-worker-1 --timeout=5s")
          kubectl("create deployment new --image=registry.k8s.io/e2e-test-images/agnhost:2.53 -- /agnhost pause")
          eventually("rollout status deployment/new --timeout=5s")
      with subtest("it comes back"):
          k8s_control_1.start()
          eventually("wait --for=condition=Ready node --all --timeout=5s")
          check_network()
    '';
  };
}
