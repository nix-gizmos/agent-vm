# The CNI plugins in the CRI guest: one directory, the same for everyone.
#
# The runtimes exec plugins from their own configs (containerd's bin_dirs,
# CRI-O's plugin_dirs); tools that check for plugins themselves, such as
# `nix-compose doctor`, read CNI_PATH. When those two disagreed, nix-compose
# reported every plugin missing and fell back to host networking.
#
# containerd's configs are checked as containerd parses them, not as text:
# it ignores a key it does not know with only a warning, and that is how
# `bin_dir` (singular, gone in config version 3) left it looking in
# /opt/cni/bin, where nothing is, so that every pod with a network failed.
# Any such warning fails this check.
#
# The directory must hold every plugin of the guest's own network and of
# nix-compose's chain.
{ pkgs, lib, config }:

let
  cniPath = config.environment.variables.CNI_PATH;
  etc = config.environment.etc;

  containerdConfigs = map (f: etc.${f}.source)
    [ "containerd/config.toml" "containerd/config-crun.toml" ];

  bridgePlugins = map (p: p.type)
    (builtins.fromJSON etc."cni/net.d/10-bridge.conflist".text).plugins;
  # nix-compose's RequiredPlugins (pkg/cni), host-local being its IPAM.
  nixComposePlugins = [ "bridge" "host-local" "portmap" "firewall" "dnsname" ];
  # host-local is the bridge network's IPAM, not an entry in its chain.
  plugins = lib.unique (bridgePlugins ++ [ "host-local" ] ++ nixComposePlugins);

  # A text comparison; hasInfix refuses strings that carry store context.
  plain = builtins.unsafeDiscardStringContext;
  crioLine = ''plugin_dirs = ["${cniPath}"]'';

  # The plugins are not wrapped with iptables; they find it on the PATH of
  # the runtime that execs them.
  runtimes = [ "containerd" "containerd-crun" "crio" ];
  noIptables = lib.filter
    (s: !(lib.elem pkgs.iptables config.systemd.services.${s}.path)) runtimes;
in
assert lib.assertMsg (lib.hasInfix (plain crioLine) (plain etc."crio/crio.conf".text))
  "cri-cni: crio.conf does not have ${crioLine}";
assert lib.assertMsg (noIptables == [ ])
  "cri-cni: iptables not on the PATH of ${toString noIptables}";
pkgs.runCommand "cri-cni" { nativeBuildInputs = [ pkgs.containerd pkgs.gnugrep ]; } ''
  fail() { echo "cri-cni: $*" >&2; exit 1; }

  for cfg in ${lib.escapeShellArgs containerdConfigs}; do
    containerd --config "$cfg" config dump > dump 2> warnings \
      || { cat warnings >&2; fail "containerd cannot parse $cfg"; }
    if grep -i 'unknown key' warnings >&2; then
      fail "containerd ignores keys in $cfg (above)"
    fi
    grep -qxF "      bin_dirs = ['${cniPath}']" dump \
      || { grep -n 'bin_dirs' dump >&2; fail "containerd's bin_dirs from $cfg is not CNI_PATH"; }
  done

  for p in ${lib.escapeShellArgs plugins}; do
    [ -x "${cniPath}/$p" ] || fail "plugin $p missing from ${cniPath}"
  done
  # dnsname execs dnsmasq; a plugin that is there but cannot find it fails
  # only when the first container starts.
  grep -qa '/nix/store/[a-z0-9]*-dnsmasq-' "$(readlink -f "${cniPath}/dnsname")" \
    || fail "dnsname does not reference a dnsmasq store path"

  echo "cri-cni: containerd and CRI-O run ${toString (lib.length plugins)} plugins from ${cniPath}" > $out
''
