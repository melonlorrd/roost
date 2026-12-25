{ pkgs }:
{
  # Date of the Ubuntu packages that VMs install. Move it together with the image.
  snapshot = "20261223T000000Z";

  ubuntu = pkgs.fetchurl {
    url = "https://cloud-images.ubuntu.com/releases/26.04/release-20261212/ubuntu-26.04-server-cloudimg-arm64.img";
    sha256 = "7fd0f52ad740e2ab1b174b3019eded655ed9334a5815098eb0e8c0056b9ee950";
  };
}
