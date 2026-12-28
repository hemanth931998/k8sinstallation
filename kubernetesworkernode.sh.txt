#!/usr/bin/env bash
# ============================================================================
#  kubernetesworkernode.sh  —  Kubernetes WORKER node setup + join
#  kubeadm + containerd 2.x + runc (matches install-k8s.sh master script)
#
#  Usage (run as a normal user that has sudo rights):
#      chmod +x kubernetesworkernode.sh
#      ./kubernetesworkernode.sh
#      ./kubernetesworkernode.sh "kubeadm join 10.0.1.4:6443 --token ... --discovery-token-ca-cert-hash sha256:..."
#
#  Overrides:
#      K8S_VERSION=v1.35 VM_IP=10.0.1.5 ./kubernetesworkernode.sh "kubeadm join ..."
# ============================================================================

# Re-run under bash if started with "sh script.sh" (dash has no pipefail)
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi

set -euo pipefail

# ---------- helpers ---------------------------------------------------------
log()  { echo -e "\n\033[1;34m>> $*\033[0m"; }
ok()   { echo -e "   \033[1;32m✔\033[0m $*"; }
warn() { echo -e "   \033[1;33m⚠\033[0m $*"; }
die()  { echo -e "\n\033[1;31m✖ $*\033[0m" >&2; exit 1; }

# Latest release tag of a GitHub repo, without the GitHub API (no rate limits)
latest_tag() {
  curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest" \
    | sed 's#.*/tag/##'
}

# ----------------------------------------------------------------------------
#  Get the join command first, so the rest can run unattended
# ----------------------------------------------------------------------------
JOIN_CMD="${*:-}"
if [[ -z "${JOIN_CMD}" ]]; then
  echo "Paste the join command from the master"
  echo "(run 'cat ~/k8s-join-command.txt' on the master to get it):"
  read -r -p "kubeadm join command: " JOIN_CMD
fi

JOIN_CMD="$(echo "${JOIN_CMD}" | sed -e 's/^[[:space:]]*sudo[[:space:]]\+//' -e 's/\\//g' | tr -s ' ')"
[[ "${JOIN_CMD}" == kubeadm\ join* ]] || die "The command must start with 'kubeadm join'. Got: ${JOIN_CMD}"

MASTER_ENDPOINT="$(echo "${JOIN_CMD}" | awk '{print $3}')"   # e.g. 10.0.1.4:6443

# ============================================================================
#  Pre-flight checks
# ============================================================================
log "Running pre-flight checks..."

[[ $EUID -eq 0 ]] && die "Run this as a normal user with sudo rights, not as root."
sudo -v || die "This user needs sudo rights."

. /etc/os-release
[[ "$ID" == "ubuntu" || "$ID" == "debian" ]] || die "Only Ubuntu/Debian are supported (found: $ID)."
ok "OS: $PRETTY_NAME"

case "$(uname -m)" in
  x86_64)  ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) die "Unsupported CPU architecture: $(uname -m)" ;;
esac
ok "Architecture: $ARCH"

export DEBIAN_FRONTEND=noninteractive

log "Installing base tools..."
sudo apt-get update -qq
sudo apt-get install -y -qq curl gpg ca-certificates apt-transport-https iproute2 >/dev/null
ok "curl, gpg, ca-certificates, iproute2"

# ============================================================================
#  Match versions & detect VM IP (same logic as master script)
# ============================================================================
log "Configuring versions and detecting VM details..."

K8S_VERSION=${K8S_VERSION:-v1.37}
if ! curl -fsSI "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" >/dev/null 2>&1; then
  MINOR=${K8S_VERSION#v1.}
  FALLBACK="v1.$((MINOR - 1))"
  warn "Apt repo for ${K8S_VERSION} not found; trying ${FALLBACK}..."
  K8S_VERSION="$FALLBACK"
  curl -fsSI "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" >/dev/null 2>&1 \
    || die "Could not find a Kubernetes apt repo for ${K8S_VERSION}."
fi

CONTAINERD_VERSION=${CONTAINERD_VERSION:-$(latest_tag containerd/containerd)}
RUNC_VERSION=${RUNC_VERSION:-$(latest_tag opencontainers/runc)}

for v in CONTAINERD_VERSION RUNC_VERSION; do
  [[ "${!v}" == v* ]] || die "Could not detect $v (got '${!v}'). Check internet/GitHub access."
done

VM_IP=${VM_IP:-$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')}
[[ -n "$VM_IP" ]] || die "Could not detect the VM IP. Re-run with VM_IP=<ip> ./kubernetesworkernode.sh"

cat <<EOF

   ┌──────────────────────────────────────────────────────┐
     Kubernetes repo : ${K8S_VERSION}
     containerd      : ${CONTAINERD_VERSION}
     runc            : ${RUNC_VERSION}
     Hostname        : $(hostname -s | tr '[:upper:]' '[:lower:]')
     VM IP           : ${VM_IP}
     Master          : ${MASTER_ENDPOINT}
   └──────────────────────────────────────────────────────┘
   All IPv4 addresses on this VM: $(hostname -I)
   (Wrong VM IP? Press Ctrl+C and re-run with VM_IP=<ip>)

EOF
sleep 5

# ============================================================================
#  STEP 1: Disable swap, firewall, and configure kernel modules
# ============================================================================
log "STEP 1: Disabling swap, firewall, and configuring kernel modules..."
sudo swapoff -a
sudo sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab
if command -v ufw >/dev/null 2>&1; then sudo ufw disable || true; fi

cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf >/dev/null
overlay
br_netfilter
EOF
sudo modprobe overlay
sudo modprobe br_netfilter

cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf >/dev/null
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sudo sysctl --system >/dev/null
ok "swap off, modules loaded, sysctl applied"

# ============================================================================
#  STEP 2: containerd 2.x + runc (matches master script)
# ============================================================================
log "STEP 2: Installing containerd ${CONTAINERD_VERSION} and runc ${RUNC_VERSION}..."

if dpkg -s containerd >/dev/null 2>&1; then
  echo "   Removing distro containerd package (1.x)..."
  sudo systemctl stop containerd 2>/dev/null || true
  sudo apt-get remove -y -qq containerd >/dev/null
fi

TMP=$(mktemp -d)
curl -fsSLo "$TMP/containerd.tgz" \
  "https://github.com/containerd/containerd/releases/download/${CONTAINERD_VERSION}/containerd-${CONTAINERD_VERSION#v}-linux-${ARCH}.tar.gz"
sudo tar Cxzf /usr/local "$TMP/containerd.tgz"

sudo mkdir -p /usr/local/lib/systemd/system
sudo curl -fsSLo /usr/local/lib/systemd/system/containerd.service \
  "https://raw.githubusercontent.com/containerd/containerd/${CONTAINERD_VERSION}/containerd.service"

sudo curl -fsSLo /usr/local/sbin/runc \
  "https://github.com/opencontainers/runc/releases/download/${RUNC_VERSION}/runc.${ARCH}"
sudo chmod 755 /usr/local/sbin/runc
rm -rf "$TMP"

sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
if grep -q 'SystemdCgroup' /etc/containerd/config.toml; then
  sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
else
  sudo sed -i "/runtimes.runc.options\]/a\            SystemdCgroup = true" /etc/containerd/config.toml
fi
grep -q 'SystemdCgroup = true' /etc/containerd/config.toml || die "Failed to set SystemdCgroup = true in containerd config."

sudo systemctl daemon-reload
sudo systemctl enable --now containerd
sudo systemctl restart containerd

cat <<EOF | sudo tee /etc/crictl.yaml >/dev/null
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
EOF
ok "containerd $(containerd --version | awk '{print $3}') running with SystemdCgroup"

# ============================================================================
#  STEP 3: Install kubeadm, kubelet, kubectl
# ============================================================================
log "STEP 3: Installing kubeadm, kubelet, and kubectl (${K8S_VERSION})..."

sudo mkdir -p -m 755 /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" \
  | sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /" \
  | sudo tee /etc/apt/sources.list.d/kubernetes.list >/dev/null

sudo apt-get update -qq
sudo apt-mark unhold kubelet kubeadm kubectl 2>/dev/null || true
sudo apt-get install -y -qq kubelet kubeadm kubectl >/dev/null
sudo apt-mark hold kubelet kubeadm kubectl >/dev/null

# Pin kubelet to the chosen IP (important on Azure VMs)
echo "KUBELET_EXTRA_ARGS=--node-ip=${VM_IP}" | sudo tee /etc/default/kubelet >/dev/null
sudo systemctl enable --now kubelet
ok "$(kubeadm version -o short) installed"

# ============================================================================
#  STEP 4: Join the cluster
# ============================================================================
if [[ -f /etc/kubernetes/kubelet.conf ]]; then
  warn "This node has already joined a cluster (/etc/kubernetes/kubelet.conf exists) — skipping join."
  warn "To re-join: sudo kubeadm reset -f && sudo rm -rf /etc/cni/net.d, then run this script again."
  exit 0
fi

log "STEP 4: Checking master API server (${MASTER_ENDPOINT})..."
if ! curl -sk --max-time 10 "https://${MASTER_ENDPOINT}/readyz" >/dev/null; then
  die "Cannot reach https://${MASTER_ENDPOINT}. Check the master is running and the Azure NSG allows TCP 6443 from this VM."
fi
ok "Master API server reachable"

log "Joining the cluster..."
# shellcheck disable=SC2086
sudo ${JOIN_CMD}

echo
echo "======================================================================"
echo " Worker '$(hostname -s)' has joined the cluster."
echo
echo " On the MASTER, verify with:"
echo "   kubectl get nodes -o wide"
echo "   kubectl get pods -n calico-system -o wide"
echo " (The node turns Ready after Calico starts on it — about 1-2 minutes.)"
echo
echo " Optional — show 'worker' in the ROLES column:"
echo "   kubectl label node $(hostname -s | tr '[:upper:]' '[:lower:]') node-role.kubernetes.io/worker=worker"
echo "======================================================================"
