# The CNI plugins in the CRI guest: one directory, the same for everyone.
#
# The runtimes exec plugins from their own configs (containerd's bin_dir,
# CRI-O's plugin_dirs); tools that check for plugins themselves, such as
# `nix-compose doctor`, read CNI_PATH. When those two disagreed, nix-compose
# reported every plugin missing and fell back to host networking while
# containerd had them. This holds them together, and checks that the
# directory has every plugin the guest's own network and nix-compose's chain
# use.
{ pkgs, lib, config }:

let
  cniPath = config.environment.variables.CNI_PATH;
  etc = config.environment.etc;

  # Each runtime config, with the line that must name the directory.
  runtimeConfigs = {
    "containerd/config.toml" = ''bin_dir = "${cniPath}"'';
    "containerd/config-crun.toml" = ''bin_dir = "${cniPath}"'';
    "crio/crio.conf" = ''plugin_dirs = ["${cniPath}"]'';
  };

  bridgePlugins = map (p: p.type)
    (builtins.fromJSON etc."cni/net.d/10-bridge.conflist".text).plugins;
  # nix-compose's RequiredPlugins (pkg/cni), host-local being its IPAM.
  nixComposePlugins = [ "bridge" "host-local" "portmap" "firewall" "dnsname" ];
  # host-local is the bridge network's IPAM, not an entry in its chain.
  plugins = lib.unique (bridgePlugins ++ [ "host-local" ] ++ nixComposePlugins);

  # A text comparison; the store paths' context is not needed for it, and
  # hasInfix refuses strings that carry one.
  plain = builtins.unsafeDiscardStringContext;
  mismatched = lib.filterAttrs
    (file: line: !(lib.hasInfix (plain line) (plain etc.${file}.text))) runtimeConfigs;
in
assert lib.assertMsg (mismatched == { })
  "cri-cni: runtime configs not using CNI_PATH (${cniPath}): ${toString (builtins.attrNames mismatched)}";
pkgs.runCommand "cri-cni" { } ''
  for p in ${lib.escapeShellArgs plugins}; do
    if [ ! -x "${cniPath}/$p" ]; then
      echo "cri-cni: plugin $p missing from ${cniPath}" >&2
      exit 1
    fi
  done
  # dnsname execs dnsmasq; a plugin that is there but cannot find it fails
  # only when the first container starts.
  if ! grep -qa '/nix/store/[a-z0-9]*-dnsmasq-' "$(readlink -f "${cniPath}/dnsname")"; then
    echo "cri-cni: dnsname does not reference a dnsmasq store path" >&2
    exit 1
  fi
  echo "cri-cni: ${toString (lib.length plugins)} plugins in ${cniPath}, used by all runtimes" > $out
''
