# One node -> a folder with its cloud-init files, bin/run and node.json.
# The @ROOST_...@ placeholders are filled in by `roost up`: the store holds nothing
# user-specific, and one build can serve several VMs.
{ lib, pkgs, node, fleet }:
let
  util = import ./util.nix { inherit lib; };
  image = (import ../images.nix { inherit pkgs; }).ubuntu;
  krunkit = import ../krunkit.nix { inherit pkgs; };
  toYAML = name: value: pkgs.runCommand name { nativeBuildInputs = [ pkgs.yq-go ]; } ''
    yq -P -o=yaml '.' ${pkgs.writeText "${name}.json" (builtins.toJSON value)} > $out
  '';

  special = [ "ready" "fleetReady" "artifacts" "kubeconfig" "notes" ];
  outputs = map (b: b.config { inherit node fleet; settings = node.settings.${b.name}; }) node.blueprints;
  checks = key: lib.concatMap (o: lib.toList (o.${key} or [ ])) outputs;
  kubeconfigs = lib.filter (k: k != null) (map (o: o.kubeconfig or null) outputs);
  notes = lib.concatStringsSep "\n" (lib.filter (s: s != "") (map (o: o.notes or "") outputs));
  artifacts = lib.foldl'
    (acc: o:
      let clash = lib.intersectLists (builtins.attrNames acc) (builtins.attrNames (o.artifacts or { })); in
      if clash != [ ] then throw "roost: ${node.name}: two blueprints define the artifact '${builtins.head clash}'"
      else acc // (o.artifacts or { }))
    { }
    outputs;

  hasData = node.data.size > 0;
  hasPrivate = node.privateIp != null;

  # blkid exits with 2 only when it finds no signature at all, so a disk that holds anything is never
  # formatted. A resize needs a check first, unless the filesystem is already mounted.
  dataScript = ''
    d=/dev/vdb
    udevadm settle
    blkid -p "$d" >/dev/null
    case $? in
      2) mkfs.ext4 -q -L roostdata -E root_owner=1000:1000 "$d" ;;
      0) findmnt -S "$d" >/dev/null || e2fsck -fp "$d"; resize2fs "$d" ;;
    esac
  '';

  base = {
    hostname = node.name;
    manage_etc_hosts = false;
    users = [{
      name = "@ROOST_USER@";
      uid = 1000;
      shell = "/bin/bash";
      lock_passwd = true;
      sudo = "ALL=(ALL) NOPASSWD:ALL";
      ssh_authorized_keys = [ "@ROOST_SSH_KEY@" ];
    }];
    ssh_pwauth = false;
    bootcmd = [
      # cloud-init skips a config that it has applied before, even if there was another one in between.
      "for i in /var/lib/cloud/instances/*; do [ $i -ef /var/lib/cloud/instance ] || rm -r $i; done"
      # Ubuntu doesn't log to krunkit's serial device. The grub setting works from the second boot, so
      # the first one copies its journal there.
      "cloud-init-per instance roost-console systemd-run --no-block --collect sh -c 'exec journalctl -b -f >/dev/hvc0'"
    ]
      ++ lib.optional hasData [ "sh" "-c" dataScript ];
    write_files = [
      {
        path = "/etc/default/grub.d/90-roost.cfg";
        content = ''GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT console=hvc0"'' + "\n";
      }
      # Written without a snapshot too, to replace the one of an earlier config.
      {
        path = "/etc/apt/apt.conf.d/50-roost-snapshot";
        content = lib.optionalString (node.snapshot != null) ''APT::Snapshot "${node.snapshot}";'' + "\n";
      }
      # The VM's clock stands still while the Mac sleeps, but its hardware clock doesn't.
      {
        path = "/usr/local/sbin/roost-clock";
        permissions = "0755";
        content = ''
          #!/bin/bash
          while sleep 5; do
            read -r rtc </sys/class/rtc/rtc0/since_epoch
            (( rtc - EPOCHSECONDS < 5 )) || hwclock --hctosys
          done
        '';
      }
      {
        path = "/etc/systemd/system/roost-clock.service";
        content = ''
          [Unit]
          Description=Correct the clock after the Mac has slept

          [Service]
          ExecStart=/usr/local/sbin/roost-clock
          Restart=always

          [Install]
          WantedBy=multi-user.target
        '';
      }
      # Ubuntu sometimes sets the hardware clock from the system clock. If that happens before
      # roost-clock runs, the time servers have to correct both.
      { path = "/etc/chrony/conf.d/roost.conf"; content = "makestep 1 -1\n"; }
      {
        path = "/etc/hosts";
        content = ''
          127.0.0.1 localhost
          ::1 localhost ip6-localhost ip6-loopback
        '' + (
          if hasPrivate then lib.concatMapStrings (n: "${n.privateIp} ${n.name}\n") fleet.nodes
          else "127.0.1.1 ${node.name}\n"
        );
      }
    ];
    runcmd = [ "update-grub" "systemctl enable --now roost-clock" "systemctl restart chrony" ];
    mounts =
      map (m: [ m.tag m.target "virtiofs" "defaults,nofail" "0" "0" ]) node.mounts
      ++ lib.optional hasData [ "LABEL=roostdata" node.data.mount "ext4" "defaults,nofail,x-systemd.device-timeout=10s" "0" "2" ]
      ++ map (k: [ "roost-${k}" "/opt/roost/${k}" "virtiofs" "ro,defaults,nofail" "0" "0" ]) (builtins.attrNames artifacts);
  };

  # cloud-init's schema rejects empty lists, such as `mounts` on a bare VM.
  userData = lib.filterAttrs (_: v: v != [ ])
    (lib.foldl' util.mergeCloudConfig base (map (o: removeAttrs o special) outputs ++ [ node.cloudInit ]));

  networkConfig = lib.recursiveUpdate {
    version = 2;
    ethernets.nat = { match.macaddress = "@ROOST_MAC@"; inherit (node) mtu; } // (
      if node.ip == null then { dhcp4 = true; dhcp-identifier = "mac"; }
      else {
        addresses = [ "${node.ip}/24" ];
        routes = [{ to = "default"; via = "192.168.77.1"; }];
        nameservers.addresses = [ "192.168.77.1" ];
      }
    );
  } (lib.optionalAttrs hasPrivate {
    # A fixed interface name, so blueprints can refer to it.
    ethernets.private = {
      match.macaddress = "@ROOST_PRIVATE_MAC@";
      set-name = "private";
      addresses = [ "${node.privateIp}/16" ];
    };
  });

  # A changed config gets a new id, so cloud-init applies it on the next `up`.
  metaData = {
    instance-id = "${node.name}-${builtins.substring 0 12 (builtins.hashString "sha256" (builtins.toJSON [ userData networkConfig ]))}";
    local-hostname = node.name;
  };

  # Guest disk names follow the order here: root is vda, data is vdb, and the seed is always last.
  devices =
    [ ''"virtio-blk,path=$D/disk.raw,format=raw"'' ]
    ++ lib.optional hasData ''"virtio-blk,path=$D/data.raw,format=raw"''
    ++ [
      ''"virtio-blk,path=$D/seed.iso,format=raw"''
      ''"virtio-net,type=unixgram,fd=4,mac=$MAC"''
    ]
    ++ lib.optional hasPrivate ''"virtio-net,type=unixgram,path=$SWITCH,mac=$PRIVATE_MAC"''
    ++ [
      "virtio-rng"
      ''"virtio-serial,logFilePath=$D/console.log"''
    ]
    ++ lib.imap1 (i: m: ''"virtio-fs,sharedDir=''${${toString i}},mountTag=${m.tag}"'') node.mounts
    ++ lib.mapAttrsToList (k: path: ''"virtio-fs,sharedDir=${path},mountTag=roost-${k}"'') artifacts;

  runScript = pkgs.writeShellScript "run-${node.name}" ''
    # Usage: run <state folder> <mac> <private mac> <switch socket> <source folder of each mount, in order>
    D="$1"; MAC="$2"; PRIVATE_MAC="$3"; SWITCH="$4"; shift 4
    exec ${pkgs.vmnet-helper}/bin/vmnet-run \
      --start-address 192.168.77.1 --end-address 192.168.77.99 --subnet-mask 255.255.255.0 --enable-isolation \
      -- ${krunkit}/bin/krunkit --cpus ${toString node.cpus} --memory ${toString node.memory} \
      ${lib.concatMapStringsSep " \\\n  " (d: "--device ${d}") devices}
  '';

  nodeJson = {
    inherit image notes;
    inherit (node) snapshot;
    ready = checks "ready";
    fleetReady = checks "fleetReady";
    kubeconfig = if kubeconfigs == [ ] then null else lib.last kubeconfigs;
    diskGiB = node.disk;
    dataGiB = node.data.size;
    mounts = map (m: m.source) node.mounts;
  };
in
pkgs.runCommand "roost-node-${node.name}" { } ''
  mkdir -p $out/cloud-init $out/bin
  { echo '#cloud-config'; cat ${toYAML "user-data" userData}; } > $out/cloud-init/user-data
  cp ${toYAML "meta-data" metaData} $out/cloud-init/meta-data
  cp ${toYAML "network-config" networkConfig} $out/cloud-init/network-config
  ln -s ${runScript} $out/bin/run
  cp ${pkgs.writeText "node.json" (builtins.toJSON nodeJson)} $out/node.json
''
