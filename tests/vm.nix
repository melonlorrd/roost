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
}
