# Vulkan on the Mac's GPU. The Mac maps GPU memory in units of 16 KiB, and a guest with 4 KiB pages
# learns that only from Linux 7.2. Ubuntu's normal kernel is 7.0.
{ ... }: {
  config = _: {
    packages = [ "linux-image-virtual-hwe-26.04-edge" "mesa-vulkan-drivers" "vulkan-tools" ];
    write_files = [{
      path = "/etc/udev/rules.d/90-roost-gpu.rules";
      content = ''SUBSYSTEM=="drm", KERNEL=="renderD*", MODE="0666"'' + "\n";
    }];
    runcmd = [
      "udevadm control --reload && udevadm trigger --subsystem-match=drm"
      ''dpkg --compare-versions "$(uname -r)" ge 7.2 || touch /run/roost-restart''
    ];
    ready = [ "vulkaninfo --summary | grep Venus" ];
  };
}
