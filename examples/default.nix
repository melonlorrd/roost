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
}
