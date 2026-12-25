# Tests of single VMs: nix run .#tests.<name>
{ mkTest }:
{
  gpu = mkTest {
    name = "gpu";
    project.vms.box.blueprints = [ "gpu" ];
    testScript = ''
      start_all()
      vulkan = "sudo -u nobody vulkaninfo --summary | grep 'Virtio-GPU Venus'"
      box.succeed(vulkan)
      with subtest("still works after a restart"):
          box.stop()
          box.start()
          box.succeed(vulkan)
    '';
  };

  # Setting the clock back stands in for the Mac's sleep, which stops a VM's clock.
  clock = mkTest {
    name = "clock";
    project.vms.box = { };
    testScript = ''
      import time

      def wait_for_correct_time(timeout):
          box.wait_until_succeeds(f"(( EPOCHSECONDS >= {int(time.time())} - 5 ))", timeout=timeout)

      start_all()
      with subtest("the hardware clock corrects the time"):
          box.succeed("date -s '-4 hours'")
          wait_for_correct_time(20)
      with subtest("time servers do it if the hardware clock is wrong too"):
          box.succeed("date -s '-4 hours'; hwclock --systohc")
          wait_for_correct_time(600)
    '';
  };

  snapshot = mkTest {
    name = "snapshot";
    project.vms = {
      old.snapshot = "20261214T000000Z";
      default = { };
      newest.snapshot = null;
    };
    testScript = ''
      def nginx(node):
          node.succeed("apt-get update")
          return node.succeed("apt-cache policy nginx | awk '/Candidate/ { print $2 }'").strip()

      start_all()
      assert nginx(old) == "1.28.3-2ubuntu1.14"
      default.succeed("apt-config dump APT::Snapshot | grep 20")
      nginx(default)
      newest.fail("apt-config dump APT::Snapshot | grep 20")
      newest.succeed(f"dpkg --compare-versions {nginx(newest)} gt {nginx(old)}")
    '';
  };
}
