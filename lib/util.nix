{ lib }:
rec {
  # Lists are appended, attribute sets merged recursively, anything else is replaced by the right side.
  mergeCloudConfig = a: b:
    a // lib.mapAttrs
      (k: new:
        let old = a.${k} or null; in
        if builtins.isList old && builtins.isList new then old ++ new
        else if builtins.isAttrs old && builtins.isAttrs new then mergeCloudConfig old new
        else new)
      b;
}
