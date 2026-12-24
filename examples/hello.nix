# A minimal blueprint: a web server with one setting.
{ lib, pkgs }:
{
  settings.greeting = lib.mkOption { type = lib.types.str; default = "hello"; description = "Text of the page."; };

  config = { node, fleet, settings }: {
    artifacts.hello = pkgs.writeTextDir "index.html" "${settings.greeting}\n";
    write_files = [{
      path = "/etc/systemd/system/hello.service";
      content = ''
        [Unit]
        RequiresMountsFor=/opt/roost/hello

        [Service]
        DynamicUser=yes
        ExecStart=/usr/bin/python3 -m http.server 8080 --directory /opt/roost/hello

        [Install]
        WantedBy=multi-user.target
      '';
    }];
    runcmd = [ "systemctl enable --now hello" ];
    ready = "curl -sf http://127.0.0.1:8080/";
    notes = "${node.name}: curl http://$(roost ${node.name} ip):8080/";
  };
}
