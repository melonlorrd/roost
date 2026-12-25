# vms and fleets -> nodes: works out names and addresses, and checks them and the blueprint settings, so
# mistakes fail before anything boots.
{ lib, pkgs, eval, builtinBlueprints }:
let
  cfg = eval.config;
  util = import ./util.nix { inherit lib; };
  fail = where: msg: throw "roost: ${where}: ${msg}";

  # Commands, and folders in the state directory.
  reserved = [ "help" "images" "list" "locks" "net" "r" "runs" ];

  optionsOf = type: lib.filter (n: !lib.hasPrefix "_" n) (builtins.attrNames (type.getSubOptions [ ]));
  vmOptions = optionsOf eval.options.vms.type;
  fleetOptions = optionsOf eval.options.fleets.type;
  roleOptions = lib.remove "roles" fleetOptions;

  blueprints = lib.mapAttrs
    (name: b:
      if lib.elem name (vmOptions ++ fleetOptions) then fail "blueprints.${name}" "this name is already an option"
      else b { inherit lib pkgs; })
    (builtinBlueprints // cfg.blueprints);
  blueprintFor = where: b:
    blueprints.${b} or (fail where "unknown blueprint '${b}' (available: ${toString (builtins.attrNames blueprints)})");

  settingsFor = path: given: b:
    (lib.evalModules {
      prefix = path ++ [ b ];
      modules = [
        { options = (blueprintFor (lib.concatStringsSep "." path) b).settings or { }; }
        { _file = "the project"; config = given.${b} or { }; }
      ];
    }).config;

  # Whatever isn't an option must be the settings of a blueprint in use.
  checkOptions = where: options: bps: given: result:
    let unknown = lib.subtractLists (options ++ bps) (builtins.attrNames given); in
    if unknown == [ ] then result
    else fail where "unknown option '${builtins.head unknown}' (options: ${toString options}; or the settings of a blueprint listed in `blueprints`)";

  checkName = where: name: result:
    if builtins.match "[a-z]([a-z0-9-]{0,38}[a-z0-9])?" name == null then
      fail where "the name '${name}' needs 1-40 lowercase letters, digits or '-', starting with a letter"
    else if lib.elem name reserved then
      fail where "'${name}' is reserved (${toString reserved})"
    else result;

  mkNode = path: c: extra:
    let
      where = lib.concatStringsSep "." path;
      tags = map (m: m.tag) c.mounts;
      bps = lib.unique c.blueprints;
      node = {
        inherit (c) cpus memory disk mtu snapshot data mounts cloudInit;
        settings = lib.genAttrs bps (settingsFor path c);
        blueprints = map (b: { name = b; inherit (blueprintFor where b) config; }) bps;
        # The address other nodes should use.
        addr = if node.privateIp != null then node.privateIp else node.ip;
      } // extra;
    in
    checkName where extra.name (
      if tags != lib.unique tags then fail where "mounts: two mounts have the same tag" else node
    );

  staticIp = where: ip:
    let last = builtins.match "192\\.168\\.77\\.([1-9][0-9]{2})" ip; in
    if last != null && lib.toInt (builtins.head last) >= 100 && lib.toInt (builtins.head last) <= 254 then ip
    else fail where "ip '${ip}' must be between 192.168.77.100 and 192.168.77.254";

  vmNode = name: v:
    checkOptions "vms.${name}" vmOptions v.blueprints v (mkNode [ "vms" name ] v {
      inherit name;
      fleet = name;
      role = "vm";
      index = 1;
      ip = if v.ip == null then null else staticIp "vms.${name}" v.ip;
      privateIp = null;
    });

  fleetNodes = name: f:
    let
      where = "fleets.${name}";
      plain = f.roles == { };
      roles = if plain then { node = { count = if f.count == null then 1 else f.count; }; } else f.roles;
      roleBlueprints = lib.concatMap (r: r.blueprints or [ ]) (builtins.attrValues roles);

      # Each role has its own address block, so adding a node never renumbers the others.
      roleNodes = block: role:
        let
          r = roles.${role};
          settings = c: removeAttrs c (fleetOptions ++ [ "_module" ]);
          c = f
            // lib.filterAttrs (k: v: v != null && lib.elem k roleOptions) r
            // lib.recursiveUpdate (settings f) (settings r)
            // {
              blueprints = f.blueprints ++ r.blueprints or [ ];
              cloudInit = util.mergeCloudConfig f.cloudInit (r.cloudInit or { });
            };
        in
        checkOptions "${where}.roles.${role}" roleOptions c.blueprints r (lib.genList
          (i: mkNode ([ "fleets" name ] ++ lib.optionals (!plain) [ "roles" role ]) c {
            name = if plain then "${name}-${toString (i + 1)}" else "${name}-${role}-${toString (i + 1)}";
            fleet = name;
            inherit role;
            index = i + 1;
            ip = null;
            privateIp = "10.100.${toString block}.${toString (i + 11)}";
          })
          r.count);
    in
    checkName where name (checkOptions where fleetOptions (f.blueprints ++ roleBlueprints) f (
      if !plain && f.count != null then fail where "set `count` on the roles, not on a fleet that has roles"
      else lib.concatLists (lib.imap0 roleNodes (builtins.attrNames roles))
    ));

  fleets = lib.mapAttrs fleetNodes cfg.fleets;
  vms = lib.mapAttrs vmNode cfg.vms;
  all = builtins.attrValues vms ++ lib.concatLists (builtins.attrValues fleets);

  duplicates = xs: lib.unique (lib.filter (x: lib.count (y: y == x) xs > 1) xs);
  sameName = duplicates (map (n: n.name) all ++ builtins.attrNames cfg.fleets);
  sameIp = duplicates (lib.filter (ip: ip != null) (map (n: n.ip) all));
in
if sameName != [ ] then throw "roost: the name '${builtins.head sameName}' is used twice"
else if sameIp != [ ] then throw "roost: two VMs have the static ip ${builtins.head sameIp}"
else {
  inherit fleets;
  nodes = lib.listToAttrs (map (n: lib.nameValuePair n.name n) all);
  # A VM is a fleet of one.
  fleetOf = node: { name = node.fleet; nodes = fleets.${node.fleet} or [ node ]; };
}
