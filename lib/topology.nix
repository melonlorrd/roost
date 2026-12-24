# vms -> nodes: checks names, addresses and blueprint settings, so mistakes fail before anything boots.
{ lib, pkgs, eval }:
let
  cfg = eval.config;
  fail = name: msg: throw "roost: vms.${name}: ${msg}";

  # Commands, and folders in the state directory.
  reserved = [ "help" "images" "list" "locks" "net" "r" "runs" ];
  nodeOptions = lib.filter (n: !lib.hasPrefix "_" n) (builtins.attrNames (eval.options.vms.type.getSubOptions [ ]));

  blueprints = lib.mapAttrs (_: b: b { inherit lib pkgs; }) cfg.blueprints;
  blueprintFor = name: b:
    blueprints.${b} or (fail name "unknown blueprint '${b}' (available: ${toString (builtins.attrNames blueprints)})");

  settingsFor = name: v: b:
    (lib.evalModules {
      prefix = [ "vms" name b ];
      modules = [
        { options = (blueprintFor name b).settings or { }; }
        { _file = "the project"; config = v.${b} or { }; }
      ];
    }).config;

  staticIp = name: ip:
    let last = builtins.match "192\\.168\\.77\\.([1-9][0-9]{2})" ip; in
    if last != null && lib.toInt (builtins.head last) >= 100 && lib.toInt (builtins.head last) <= 254 then ip
    else fail name "ip '${ip}' must be between 192.168.77.100 and 192.168.77.254";

  mkNode = name: v:
    let
      unknown = lib.subtractLists (nodeOptions ++ v.blueprints) (builtins.attrNames v);
      tags = map (m: m.tag) v.mounts;
      node = {
        inherit name;
        inherit (v) cpus memory disk mtu data mounts cloudInit;
        ip = if v.ip == null then null else staticIp name v.ip;
        # The address other nodes should use.
        addr = node.ip;
        settings = lib.genAttrs v.blueprints (settingsFor name v);
        blueprints = map (b: { name = b; inherit (blueprintFor name b) config; }) v.blueprints;
      };
    in
    if builtins.match "[a-z]([a-z0-9-]{0,38}[a-z0-9])?" name == null then
      fail name "a name needs 1-40 lowercase letters, digits or '-', starting with a letter"
    else if lib.elem name reserved then
      fail name "'${name}' is reserved (${toString reserved})"
    else if unknown != [ ] then
      fail name "unknown option '${builtins.head unknown}' (options: ${toString nodeOptions}; or the settings of a blueprint listed in `blueprints`)"
    else if tags != lib.unique tags then
      fail name "mounts: two mounts have the same tag"
    else node;

  nodes = lib.mapAttrs mkNode cfg.vms;
  ips = lib.filter (ip: ip != null) (lib.mapAttrsToList (_: n: n.ip) nodes);
in
assert lib.assertMsg (ips == lib.unique ips) "roost: two VMs have the same static ip";
{ inherit nodes; }
