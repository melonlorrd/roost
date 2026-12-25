{
  blueprints.hello = import ./hello.nix;

  vms.dev = {
    cpus = 4;
    memory = 4096;
    data.size = 20;
    mounts = [{ tag = "project"; source = "."; target = "/mnt/project"; }];
  };

  vms.web = {
    blueprints = [ "hello" ];
    hello.greeting = "hello from roost";
  };

  vms.vulkan.blueprints = [ "gpu" ];

  fleets.k3s = {
    blueprints = [ "k3s" ];
    roles.server.count = 1;
    roles.agent = { count = 2; memory = 1024; };
  };

  fleets.kubeadm = {
    blueprints = [ "kubeadm" ];
    roles.control.data.size = 5;
    roles.worker = { count = 2; memory = 1024; kubeadm = { runtimeClasses = [ "gvisor" ]; gpu.type = "fake"; }; };
  };

  fleets.etcd = {
    blueprints = [ "etcd" ];
    count = 3;
    cpus = 1;
    memory = 1024;
    data.size = 5;
  };

  fleets.valkey = {
    blueprints = [ "valkey" ];
    count = 3;
    cpus = 1;
    memory = 1024;
    valkey.maxmemory = "256mb";
  };

  fleets.search = {
    blueprints = [ "opensearch" ];
    count = 3;
    data.size = 10;
  };
}
