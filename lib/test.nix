{ lib, pkgs, roost, mkProject, python, tools }:
{ name, project, testScript, hostPackages ? [ ] }:
let
  # Two runs at once can't share a static address.
  dhcpOnly = {
    options.vms = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule { config.ip = lib.mkForce null; });
    };
  };
  inherit ((mkProject { imports = [ project dhcpOnly ]; }).legacyPackages.aarch64-darwin) nodes roostInfo;

  globals = [ "host" "nodes" "start_all" "subtest" ];
  clash = lib.filter (n: lib.elem (lib.replaceStrings [ "-" ] [ "_" ] n) globals) (builtins.attrNames nodes);

  config = pkgs.writeText "${name}.json" (builtins.toJSON {
    inherit name;
    inherit (roostInfo) fleets;
    nodes = lib.mapAttrs (n: info: info // { out = nodes.${n}; }) roostInfo.nodes;
    testScript = pkgs.writeText "testScript.py" testScript;
    roost = lib.getExe roost;
  });
in
if clash != [ ] then throw "roost: ${name}: the VM name '${builtins.head clash}' is taken by a testScript global"
else pkgs.writeShellScriptBin name ''
  export PATH=${lib.makeBinPath (hostPackages ++ tools)}:$PATH
  exec ${python} -I ${../scripts}/roost_test.py ${config} "$@"
''
