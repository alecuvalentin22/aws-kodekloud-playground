#!/usr/bin/env bash
# Onboard the Larchwood trainee onto the lab -- from the owner's Mac.
#
#   homelab/mac/onboard-trainee.sh <gitlab-username>                 SSH key + kubeconfig + lab CA
#   homelab/mac/onboard-trainee.sh <gitlab-username> --bootstrap     ... and the 24 h break-glass kubeconfig
#   homelab/mac/onboard-trainee.sh <gitlab-username> --dry-run       print what it would do, change nothing
#   homelab/mac/onboard-trainee.sh <gitlab-username> --renew         re-issue credentials that already exist
#   homelab/mac/onboard-trainee.sh <gitlab-username> --skip-ssh      credentials only (no key is fetched or authorized)
#   homelab/mac/onboard-trainee.sh <gitlab-username> --user NAME     other WSL/kube user (default: antonia; used for tests)
#
# What it does, in order (each step is safe to repeat):
#   1. WSL account `antonia` on the lab box: no password, NOT in sudo/docker/incus/kvm.
#   2. https://gitlab.com/<username>.keys -> her SSH keys, authorized the way every other
#      outsider is (homelab/mac/authorize-key.sh: Windows side "drills only" = tunnel to WSL, no
#      Windows shell; WSL side = her own account). Public keys only; nothing private is touched.
#   3. In /home/antonia/larchwood/ (dir 700, files 600, owner antonia):
#        kubeconfig            user antonia, group larchwood-engineers, 30 days
#        kubeconfig-bootstrap  user antonia-bootstrap, group larchwood-bootstrap, 24 h (ONLY with --bootstrap)
#        lab-root-ca.crt/.key  the lab root CA, for her cert-manager ClusterIssuer (bootstrap exception)
#        README.txt            what each file is, and that none of them ever goes into Git/GitLab
#
# Kubernetes credentials come from the CertificateSigningRequest API (signer
# kubernetes.io/kube-apiserver-client, so the RKE2 client CA signs them). The private key is made
# ON THE BOX in her folder and never leaves it; only the CSR (public) travels. The CSR object is
# deleted afterwards (that does not revoke the certificate: it simply expires).
# The API server in her kubeconfig is https://<lan ip>:6443 (HAProxy), verified with the cluster CA.
# What the groups may DO is RBAC in the cluster (homelab/platform), not decided here.
#
# Needs on the Mac: ssh access to the lab as the owner, kubectl, curl, openssl, and an admin
# kubeconfig (HOMELAB_ADMIN_KUBECONFIG, default homelab/generated/rke2-lan.kubeconfig).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$HERE/lan.env"
WSL="${HOMELAB_SSH_WSL:-homelab-1-wsl}"
ADMIN_KC="${HOMELAB_ADMIN_KUBECONFIG:-$HERE/generated/rke2-lan.kubeconfig}"
API="https://${HOMELAB_LAN_IP}:6443"
DAYS=30
GROUP=larchwood-engineers
BOOT_GROUP=larchwood-bootstrap
BOOT_HOURS=24
CA_DIR=/etc/homelab/pki

die() { echo "error: $*" >&2; exit 1; }
say() { printf '==> %s\n' "$*"; }
usage() { sed -n '2,12p' "${BASH_SOURCE[0]}" >&2; exit 2; }

GL="" BOOTSTRAP=0 DRY=0 RENEW=0 SKIP_SSH=0 TUSER=antonia
while (($#)); do
  case $1 in
    --bootstrap) BOOTSTRAP=1 ;;
    --dry-run) DRY=1 ;;
    --renew) RENEW=1 ;;
    --skip-ssh) SKIP_SSH=1 ;;
    --user) shift; TUSER=${1:-} ;;
    -h|--help) usage ;;
    -*) echo "unknown option $1" >&2; usage ;;
    *) [[ -z $GL ]] || usage; GL=$1 ;;
  esac
  shift
done
[[ -n $GL ]] || usage
[[ $GL =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || die "not a GitLab username: $GL"
[[ $TUSER =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "bad --user: $TUSER"
HOME_DIR=/home/$TUSER
DEST=$HOME_DIR/larchwood
BOOT_USER=$TUSER-bootstrap

for t in ssh kubectl curl openssl base64; do command -v "$t" >/dev/null || die "$t not found on this Mac"; done
[[ -r $ADMIN_KC ]] || die "no admin kubeconfig at $ADMIN_KC (set HOMELAB_ADMIN_KUBECONFIG)"
ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$WSL" true || die "ssh $WSL does not work from this Mac (is the lab awake? lab-status)"
kc() { kubectl --kubeconfig "$ADMIN_KC" "$@"; }
kc get --raw /readyz >/dev/null || die "the admin kubeconfig cannot reach the cluster API"

# ---------------------------------------------------------------------------------------------
say "1/5 SSH keys from https://gitlab.com/$GL.keys"
KEYS=""
if ((SKIP_SSH)); then
  echo "    skipped (--skip-ssh)"
else
  RAW=$(curl -fsS --max-time 20 "https://gitlab.com/$GL.keys") || die "could not fetch gitlab.com/$GL.keys (no such user, or the profile hides keys?)"
  KEYS=$(printf '%s\n' "$RAW" | grep -E '^(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-rsa) [A-Za-z0-9+/]+=*( |$)' || true)
  [[ -n $KEYS ]] || die "gitlab.com/$GL.keys has no usable public key (she must add one under GitLab > Preferences > SSH Keys)"
  while IFS= read -r l; do
    echo "    $(ssh-keygen -lf <(printf '%s\n' "$l") 2>/dev/null || echo "unreadable key: ${l:0:30}...")"
  done <<<"$KEYS"
fi

# ---------------------------------------------------------------------------------------------
say "plan"
cat <<EOF
    lab box:    $WSL   (WSL account: $TUSER, home $HOME_DIR, files in $DEST)
    API server: $API (cluster CA from $ADMIN_KC)
    kubeconfig: user $TUSER, group $GROUP, $DAYS days
    bootstrap:  $( ((BOOTSTRAP)) && echo "user $BOOT_USER, group $BOOT_GROUP, $BOOT_HOURS h" || echo "not requested (add --bootstrap)")
    lab CA:     $CA_DIR/ca.crt + ca.key on the box -> $DEST/lab-root-ca.crt/.key
    existing credentials: $( ((RENEW)) && echo "re-issued (--renew)" || echo "kept if present (--renew to replace)")
EOF
if ((DRY)); then
  echo "    [dry-run] would: create/lock the WSL account, authorize the keys above via authorize-key.sh"
  echo "    [dry-run]        (HOMELAB_WSL_USER=$TUSER), issue the CSR(s) through the API, write the files, verify with 'kubectl auth whoami'."
  echo "    [dry-run] nothing was changed."
  exit 0
fi

# ---------------------------------------------------------------------------------------------
say "2/5 WSL account $TUSER"
ssh "$WSL" bash -s -- "$TUSER" <<'REMOTE'
set -euo pipefail
u=$1
id "$u" >/dev/null 2>&1 || sudo -n useradd -m -s /bin/bash -U "$u"
sudo -n passwd -l "$u" >/dev/null           # key-only; sshd has PasswordAuthentication no anyway
for g in sudo docker incus-admin incus kvm adm lxd; do
  if id -nG "$u" | tr ' ' '\n' | grep -qx "$g"; then echo "removing $u from group $g"; sudo -n gpasswd -d "$u" "$g" >/dev/null; fi
done
sudo -n chmod 750 "/home/$u"
echo "    $u: $(id "$u")"
REMOTE
if ((!SKIP_SSH)); then
  n=0
  while IFS= read -r l; do
    n=$((n + 1)); tmp=$(mktemp); printf '%s\n' "$l" >"$tmp"
    HOMELAB_WSL_USER=$TUSER "$HERE/mac/authorize-key.sh" "$tmp" | grep -E '^(key|windows|wsl)' || true
    rm -f "$tmp"
  done <<<"$KEYS"
  say "ssh config for her Mac: see the end of 'HOMELAB_WSL_USER=$TUSER homelab/mac/authorize-key.sh <key.pub>' (User $TUSER); join.sh pins the host keys"
fi

ssh -n "$WSL" "sudo -n install -d -m 700 -o $TUSER -g $TUSER $DEST"

# ---------------------------------------------------------------------------------------------
# issue_kubeconfig <file name> <kube user (CN)> <group (O)> <seconds>
issue_kubeconfig() {
  local file=$1 cn=$2 grp=$3 secs=$4 exists
  exists=$(ssh -n "$WSL" "sudo -n test -s $DEST/$file && echo yes || echo no")
  if [[ $exists == yes && $RENEW -eq 0 ]]; then echo "    $file exists: kept (--renew to re-issue)"; return 0; fi

  local csr name crt ca
  # The private key is generated here, in her folder, by her account; only the CSR leaves.
  csr=$(ssh -n "$WSL" sudo -n -u "$TUSER" bash -c "'umask 077; cd $DEST && openssl ecparam -name prime256v1 -genkey -noout -out .$file.key && openssl req -new -key .$file.key -subj /CN=$cn/O=$grp'")
  [[ $csr == *"BEGIN CERTIFICATE REQUEST"* ]] || die "no CSR came back for $cn"
  name="$cn-$(date +%s)"
  kc apply -f - >/dev/null <<EOF
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: $name
spec:
  request: $(printf '%s\n' "$csr" | base64 | tr -d '\n')
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: $secs
  usages: [client auth]
EOF
  kc certificate approve "$name" >/dev/null
  crt=""
  for _ in $(seq 1 30); do
    crt=$(kc get csr "$name" -o jsonpath='{.status.certificate}')
    [[ -n $crt ]] && break
    sleep 1
  done
  [[ -n $crt ]] || { kc delete csr "$name" >/dev/null || true; die "CSR $name was approved but not signed (kube-controller-manager signer?)"; }
  ca=$(kc config view --raw --minify -o 'jsonpath={.clusters[0].cluster.certificate-authority-data}')
  [[ -n $ca ]] || die "the admin kubeconfig has no certificate-authority-data"
  kc delete csr "$name" >/dev/null

  # Assemble the kubeconfig on the box; the key never travels.
  ssh "$WSL" sudo -n -u "$TUSER" bash -s -- "$DEST" "$file" "$cn" "$API" "$ca" "$crt" <<'REMOTE'
set -euo pipefail
umask 077
dest=$1 file=$2 cn=$3 api=$4 ca=$5 crt=$6
key=$(base64 -w0 "$dest/.$file.key")
cat >"$dest/$file.new" <<KC
apiVersion: v1
kind: Config
clusters:
- name: larchwood-lab
  cluster:
    server: $api
    certificate-authority-data: $ca
users:
- name: $cn
  user:
    client-certificate-data: $crt
    client-key-data: $key
contexts:
- name: larchwood-lab
  context: {cluster: larchwood-lab, user: $cn}
current-context: larchwood-lab
KC
chmod 600 "$dest/$file.new"
mv "$dest/$file.new" "$dest/$file"
rm -f "$dest/.$file.key"
REMOTE
  local who
  who=$(ssh -n "$WSL" sudo -n -u "$TUSER" kubectl --kubeconfig "$DEST/$file" auth whoami 2>&1 | tr '\n' ' ') || true
  echo "    $file: $who"
  expiry=$(ssh -n "$WSL" "sudo -n grep client-certificate-data $DEST/$file | awk '{print \$2}' | base64 -d | openssl x509 -noout -enddate" 2>/dev/null || true)
  echo "    $file: certificate $expiry"
}

say "3/5 kubeconfig ($TUSER, group $GROUP, $DAYS days)"
issue_kubeconfig kubeconfig "$TUSER" "$GROUP" $((DAYS * 86400))

say "4/5 break-glass kubeconfig"
if ((BOOTSTRAP)); then
  issue_kubeconfig kubeconfig-bootstrap "$BOOT_USER" "$BOOT_GROUP" $((BOOT_HOURS * 3600))
else
  echo "    not requested (--bootstrap). Any kubeconfig-bootstrap already there is left alone."
fi

# ---------------------------------------------------------------------------------------------
say "5/5 lab root CA for her cert-manager issuer + README"
ssh -n "$WSL" "set -e; sudo -n test -s $CA_DIR/ca.key || { echo 'no CA on the box: ansible-playbook -i homelab/inventory.ini playbooks/homelab.yml --tags pki' >&2; exit 1; }
  sudo -n install -m 600 -o $TUSER -g $TUSER $CA_DIR/ca.crt $DEST/lab-root-ca.crt
  sudo -n install -m 600 -o $TUSER -g $TUSER $CA_DIR/ca.key $DEST/lab-root-ca.key"

make_readme() {
cat <<EOF
Larchwood lab: your credentials ($(date +%F))
==========================================

This folder is private to you (directory 700, files 600). The files are credentials:
NEVER put any of them into Git, GitLab, a chat, a ticket or a screenshot, and never
into a Docker image or a Helm values file that is committed.

kubeconfig
    Your kubectl access to the lab's Kubernetes: user "$TUSER", group "$GROUP",
    valid $DAYS days from the day it was issued (see "Certificate expires" below).
    On this box:   export KUBECONFIG=\$HOME/larchwood/kubeconfig ; kubectl auth whoami
    From your Mac: copy it over SSH (scp), chmod 600 it, and use it the same way. The API
    is $API (the lab's PC on the home Wi-Fi only).
    Before it expires ask the lab owner for a new one; an expired certificate cannot be renewed
    by you. What you may do in the cluster is decided by RBAC for the group "$GROUP".

kubeconfig-bootstrap   (only exists if the owner asked for it)
    Break-glass: user "$BOOT_USER", group "$BOOT_GROUP", valid only 24 hours.
    It exists so you can create the very first RBAC/namespaces for your platform before your
    own GitOps is running. Use it for that, then stop using it and delete the file. Day to day
    use "kubeconfig".

lab-root-ca.crt   lab-root-ca.key
    The lab's root CA ("Larchwood Lab Root CA", valid 10 years, name-constrained to
    lab.internal). This is a bootstrap exception: your cert-manager ClusterIssuer needs the
    CA key to sign the certificates for *.lw.lab.internal. Typical use, once:
      kubectl -n cert-manager create secret tls lab-root-ca --cert=lab-root-ca.crt --key=lab-root-ca.key
    ...then delete lab-root-ca.key from every place except that Secret.
    lab-root-ca.crt alone is public (the lab nodes already trust it; import it on your Mac to
    open https://*.lw.lab.internal without warnings). The KEY is the secret: whoever holds it can
    issue certificates the lab trusts.

README.txt
    This file.

Contract with the lab
    names        *.lw.lab.internal (resolved by the lab's DNS; see homelab/README.md "Local DNS")
    HTTPS        the lab passes TLS for *.lw.lab.internal straight through to NodePort 30443
                 on every node: your gateway must listen there and terminate TLS itself
    registry     harbor.lw.lab.internal: the nodes' containerd already trusts the lab CA for it
EOF
}
make_readme | ssh "$WSL" "sudo -n tee $DEST/README.txt >/dev/null && sudo -n chown $TUSER:$TUSER $DEST/README.txt && sudo -n chmod 600 $DEST/README.txt"
ssh -n "$WSL" "sudo -n chown -R $TUSER:$TUSER $DEST; sudo -n chmod 700 $DEST; sudo -n find $DEST -type f -exec chmod 600 {} +; sudo -n ls -l $DEST | sed 's/^/    /'"
echo
echo "done. Her ssh config is the one authorize-key.sh prints (User $TUSER, via homelab-1); join.sh pins the host keys."
echo "If she has no key yet: re-run with her GitLab username once she has added one."
