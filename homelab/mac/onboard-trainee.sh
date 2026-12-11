#!/usr/bin/env bash
# Onboard the Larchwood trainee onto the lab -- from the owner's Mac. She gets NO account on the
# lab box: her credentials travel as ONE age-encrypted file in a private GitLab project, and only
# her SSH private key can open it.
#
#   homelab/mac/onboard-trainee.sh <gitlab-username>               30-day kubeconfig + lab CA, encrypted, committed
#   homelab/mac/onboard-trainee.sh <gitlab-username> --bootstrap   DEPRECATED, not needed: her group is cluster-admin; adds a 24 h kubeconfig
#   homelab/mac/onboard-trainee.sh <gitlab-username> --renew       issue a new bundle over the existing one
#   homelab/mac/onboard-trainee.sh <gitlab-username> --dry-run     print what it would do, change nothing
#
# Why no WSL account: a non-sudo WSL user can still run Windows commands as the owner through
# interop and write /mnt/c. So nothing of hers lives on the box, and nothing of the lab's lives
# on hers except what is in the bundle.
#
# What it does, in order:
#   1. https://gitlab.com/<username>.keys -> her SSH public keys (ssh-ed25519 / ssh-rsa; age can
#      encrypt to those only). No key = stop; she adds one under GitLab > Preferences > SSH Keys.
#   2. On the lab box (ssh homelab-1-wsl), in a root-only directory on tmpfs (/dev/shm): the client
#      key + CSR (user antonia, group larchwood-engineers, 30 days; with --bootstrap also
#      antonia-bootstrap in larchwood-bootstrap, 24 h). The CSR goes through the Kubernetes API
#      (signer kubernetes.io/kube-apiserver-client, so the RKE2 client CA signs it) and is approved
#      from this Mac with the admin kubeconfig. The private key never leaves the box.
#   3. On the box: kubeconfig(s) (server https://<lan ip>:6443, the cluster CA), lab-root-ca.crt/.key
#      (from /etc/homelab/pki), README.txt -> tar -> age -R <her keys> -> bundle.tar.age.
#      The plaintext directory is shredded, the CSR objects are deleted (that does not revoke the
#      certificate: it simply expires).
#   4. Only the .age file is copied back to this Mac and committed to the GitLab project
#      larchwood-stays/platform/onboarding as bundles/<username>.tar.age (the project is created,
#      private, with a README that says how to decrypt it, if it is missing).
# What the groups may DO is RBAC in the cluster (homelab/platform), not decided here. At the time of
# writing larchwood-engineers is bound to cluster-admin, with the CEO's namespaces fenced against accidents.
#
# GitLab rules: the API token is read from ~/.config/larchwood/gitlab.token (never printed; the
# script asserts it belongs to $GITLAB_OWNER first). Git goes over SSH only, host alias
# gitlab-larchwood in ~/.ssh/config, identity "Larchwood Dev Team" + the account's commit e-mail.
# Never glab, never HTTPS git.
#
# Needs on the Mac: ssh to the lab box as the owner, kubectl, age is NOT needed (the box encrypts),
# curl, git, python3, and an admin kubeconfig (HOMELAB_ADMIN_KUBECONFIG, default
# homelab/generated/rke2-lan.kubeconfig). `age` on the box: roles/homelab (--tags pki).
#
# Test flags (hidden): --pubkey-file F   use these public keys instead of fetching from GitLab
#                      --no-commit       build and encrypt, never touch GitLab; keep the .age file
#                                        in $ONBOARD_OUT_DIR (default $TMPDIR/larchwood-onboarding)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$HERE/lan.env"
WSL="${HOMELAB_SSH_WSL:-homelab-1-wsl}"
ADMIN_KC="${HOMELAB_ADMIN_KUBECONFIG:-$HERE/generated/rke2-lan.kubeconfig}"
API="https://${HOMELAB_LAN_IP}:6443"
TUSER=antonia
DAYS=30
GROUP=larchwood-engineers
BOOT_USER=antonia-bootstrap
BOOT_GROUP=larchwood-bootstrap
BOOT_HOURS=24
CA_DIR=/etc/homelab/pki
GITLAB_OWNER=valivalorosu21
GL_TOKEN_FILE="${GITLAB_TOKEN_FILE:-$HOME/.config/larchwood/gitlab.token}"
GL_API=https://gitlab.com/api/v4
GL_GROUP=larchwood-stays/platform
GL_PROJECT=onboarding
GL_PATH=$GL_GROUP/$GL_PROJECT
GL_REMOTE="git@gitlab-larchwood:$GL_PATH.git"
GL_IDENT_NAME="Larchwood Dev Team"
OUT_DIR="${ONBOARD_OUT_DIR:-${TMPDIR:-/tmp}/larchwood-onboarding}"

die() { echo "error: $*" >&2; exit 1; }
say() { printf '==> %s\n' "$*"; }
usage() { sed -n '2,8p' "${BASH_SOURCE[0]}" >&2; exit 2; }

GLUSER="" BOOTSTRAP=0 DRY=0 RENEW=0 NO_COMMIT=0 PUBKEY_FILE=""
while (($#)); do
  case $1 in
    --bootstrap) BOOTSTRAP=1 ;;
    --dry-run) DRY=1 ;;
    --renew) RENEW=1 ;;
    --no-commit) NO_COMMIT=1 ;;
    --pubkey-file) shift; PUBKEY_FILE=${1:-}; [[ -r $PUBKEY_FILE ]] || die "--pubkey-file: cannot read '$PUBKEY_FILE'" ;;
    -h|--help) usage ;;
    -*) echo "unknown option $1" >&2; usage ;;
    *) [[ -z $GLUSER ]] || usage; GLUSER=$1 ;;
  esac
  shift
done
[[ -n $GLUSER ]] || usage
[[ $GLUSER =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] || die "not a GitLab username: $GLUSER"
[[ -z $PUBKEY_FILE || $NO_COMMIT -eq 1 ]] || die "--pubkey-file only together with --no-commit (test mode never writes to GitLab)"
BUNDLE_NAME=$GLUSER.tar.age

for t in ssh kubectl curl base64; do command -v "$t" >/dev/null || die "$t not found on this Mac"; done
((NO_COMMIT)) || for t in git python3; do command -v "$t" >/dev/null || die "$t not found on this Mac"; done
[[ -r $ADMIN_KC ]] || die "no admin kubeconfig at $ADMIN_KC (set HOMELAB_ADMIN_KUBECONFIG)"
ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$WSL" true || die "ssh $WSL does not work from this Mac (is the lab awake? lab-status)"
ssh -n "$WSL" 'command -v age >/dev/null && command -v kubectl >/dev/null && command -v shred >/dev/null' \
  || die "the box needs age, kubectl and shred: ansible-playbook -i homelab/inventory.ini playbooks/homelab.yml --tags pki"
kc() { kubectl --kubeconfig "$ADMIN_KC" "$@"; }
kc get --raw /readyz >/dev/null || die "the admin kubeconfig cannot reach the cluster API"

# --- GitLab API: the token never appears in argv or in output -----------------------------------
# gl <METHOD> <path> [curl args...]  (body to stdout, HTTP errors are errors)
gl() {
  local method=$1 path=$2; shift 2
  [[ -r $GL_TOKEN_FILE ]] || die "no GitLab token at $GL_TOKEN_FILE"
  { printf 'header = "PRIVATE-TOKEN: '; tr -d '\n\r ' <"$GL_TOKEN_FILE"; printf '"\n'; } \
    | curl -fsS --max-time 30 -K - -X "$method" "$@" "$GL_API/$path"
}
urlenc() { python3 -c 'import sys,urllib.parse as u;print(u.quote(sys.argv[1],safe=""))' "$1"; }
jget() { python3 -c 'import sys,json;d=json.load(sys.stdin);v=d.get(sys.argv[1]);print("" if v is None else v)' "$1"; }

LOCAL_TMP=$(mktemp -d "${TMPDIR:-/tmp}/onboard.XXXXXX")
WORK="" ; CSRS=()
cleanup() {
  local rc=$?
  set +e
  if [[ -n $WORK ]]; then
    ssh -n "$WSL" "sudo -n bash -c 'cd $WORK 2>/dev/null && find . -type f -exec shred -u {} + ; cd / && rm -rf $WORK'" >/dev/null 2>&1
  fi
  for c in ${CSRS[@]+"${CSRS[@]}"}; do kc delete csr "$c" --ignore-not-found >/dev/null 2>&1; done
  rm -rf "$LOCAL_TMP"
  exit $rc
}
trap cleanup EXIT

# --------------------------------------------------------------------------------------------
say "1/5 her SSH public keys"
KEYS_FILE=$LOCAL_TMP/recipients.txt
if [[ -n $PUBKEY_FILE ]]; then
  RAW=$(cat "$PUBKEY_FILE"); echo "    (test) from $PUBKEY_FILE"
else
  RAW=$(curl -fsS --max-time 20 "https://gitlab.com/$GLUSER.keys") \
    || die "could not fetch gitlab.com/$GLUSER.keys (no such user, or her profile hides keys?)"
fi
printf '%s\n' "$RAW" | grep -E '^(ssh-ed25519|ssh-rsa) [A-Za-z0-9+/]+=*( |$)' >"$KEYS_FILE" || true
[[ -s $KEYS_FILE ]] || die "gitlab.com/$GLUSER.keys has no ssh-ed25519 or ssh-rsa key (age encrypts to those only). She must add one under GitLab > Preferences > SSH Keys."
while IFS= read -r l; do
  echo "    $(ssh-keygen -lf <(printf '%s\n' "$l") 2>/dev/null || echo "unreadable key: ${l:0:30}...")"
done <"$KEYS_FILE"

# --------------------------------------------------------------------------------------------
BUNDLE_EXISTS=no
if ((!NO_COMMIT)); then
  say "2/5 GitLab: account, project"
  who=$(gl GET user | jget username) || die "GitLab API call failed (token expired?)"
  [[ $who == "$GITLAB_OWNER" ]] || die "the token belongs to '$who', expected $GITLAB_OWNER: refusing to continue"
  echo "    token belongs to $who"
  if PROJ=$(gl GET "projects/$(urlenc "$GL_PATH")" 2>/dev/null); then
    echo "    project $GL_PATH exists (visibility $(printf '%s' "$PROJ" | jget visibility))"
    [[ $(printf '%s' "$PROJ" | jget visibility) == private ]] || die "$GL_PATH is not private"
    if gl GET "projects/$(urlenc "$GL_PATH")/repository/files/$(urlenc "bundles/$BUNDLE_NAME")?ref=main" >/dev/null 2>&1; then
      BUNDLE_EXISTS=yes
      ((RENEW)) || die "bundles/$BUNDLE_NAME already exists in $GL_PATH: add --renew to issue a new one over it"
    fi
  else
    echo "    project $GL_PATH is missing: $( ((DRY)) && echo 'would be created' || echo 'will be created') (private)"
  fi
  COMMIT_EMAIL=$(gl GET user | jget commit_email)
  [[ -n $COMMIT_EMAIL ]] || COMMIT_EMAIL=$(gl GET user | jget email)
else
  say "2/5 GitLab: skipped (--no-commit)"
fi

# --------------------------------------------------------------------------------------------
say "plan"
cat <<EOF
    lab box:    $WSL (nothing of hers stays there: temp dir on tmpfs, shredded at the end)
    API server: $API (cluster CA from $ADMIN_KC)
    kubeconfig: user $TUSER, group $GROUP, $DAYS days
    bootstrap:  $( ((BOOTSTRAP)) && echo "user $BOOT_USER, group $BOOT_GROUP, $BOOT_HOURS h" || echo "not requested (deprecated: larchwood-engineers is cluster-admin)")
    lab CA:     $CA_DIR/ca.crt + ca.key on the box -> lab-root-ca.crt/.key in the bundle
    encrypted:  age to $(wc -l <"$KEYS_FILE" | tr -d ' ') SSH key(s) of $GLUSER -> $BUNDLE_NAME
    commit:     $( ((NO_COMMIT)) && echo "no (--no-commit); kept in $OUT_DIR" || echo "$GL_PATH bundles/$BUNDLE_NAME ($( [[ $BUNDLE_EXISTS == yes ]] && echo 'replaces the existing one' || echo 'new'))")
EOF
if ((DRY)); then
  echo "    [dry-run] would: create a root-only dir on the box, make key + CSR, approve it through the API,"
  echo "    [dry-run]        build kubeconfig(s) + lab CA + README.txt, tar, age-encrypt, shred, delete the CSRs,"
  echo "    [dry-run]        copy $BUNDLE_NAME back, commit it to GitLab. Nothing was changed."
  exit 0
fi

# --------------------------------------------------------------------------------------------
say "3/5 credentials on the box"
WORK=$(ssh -n "$WSL" "sudo -n mktemp -d /dev/shm/onboard.XXXXXX")
[[ $WORK == /dev/shm/onboard.* ]] || die "unexpected temp dir '$WORK'"
ssh -n "$WSL" "sudo -n install -d -m 700 $WORK/files"
CA_DATA=$(kc config view --raw --minify -o 'jsonpath={.clusters[0].cluster.certificate-authority-data}')
[[ -n $CA_DATA ]] || die "the admin kubeconfig has no certificate-authority-data"

# issue_kubeconfig <file name> <kube user (CN)> <group (O)> <seconds>
issue_kubeconfig() {
  local file=$1 cn=$2 grp=$3 secs=$4 csr name crt
  csr=$(ssh -n "$WSL" sudo -n bash -c "'umask 077; cd $WORK && openssl ecparam -name prime256v1 -genkey -noout -out $file.key && openssl req -new -key $file.key -subj /CN=$cn/O=$grp'")
  [[ $csr == *"BEGIN CERTIFICATE REQUEST"* ]] || die "no CSR came back for $cn"
  name="$cn-$(date +%s)"; CSRS+=("$name")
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
  [[ -n $crt ]] || die "CSR $name was approved but not signed (kube-controller-manager signer?)"
  ssh "$WSL" sudo -n bash -s -- "$WORK" "$file" "$cn" "$API" "$CA_DATA" "$crt" <<'REMOTE'
set -euo pipefail
umask 077
work=$1 file=$2 cn=$3 api=$4 ca=$5 crt=$6
key=$(base64 -w0 "$work/$file.key")
cat >"$work/files/$file" <<KC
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
shred -u "$work/$file.key"
REMOTE
  echo "    $file: $(ssh -n "$WSL" "sudo -n kubectl --kubeconfig $WORK/files/$file auth whoami 2>&1 | tr '\n' ' '")"
  echo "    $file: certificate $(ssh -n "$WSL" "sudo -n grep client-certificate-data $WORK/files/$file | awk '{print \$2}' | base64 -d | openssl x509 -noout -enddate" 2>/dev/null)"
}
issue_kubeconfig kubeconfig "$TUSER" "$GROUP" $((DAYS * 86400))
if ((BOOTSTRAP)); then
  issue_kubeconfig kubeconfig-bootstrap "$BOOT_USER" "$BOOT_GROUP" $((BOOT_HOURS * 3600))
else
  echo "    break-glass kubeconfig: not requested (--bootstrap is deprecated)"
fi

say "4/5 lab root CA + README, tar, age"
ssh -n "$WSL" "set -e; sudo -n test -s $CA_DIR/ca.key || { echo 'no CA on the box: ansible-playbook -i homelab/inventory.ini playbooks/homelab.yml --tags pki' >&2; exit 1; }
  sudo -n install -m 600 $CA_DIR/ca.crt $WORK/files/lab-root-ca.crt
  sudo -n install -m 600 $CA_DIR/ca.key $WORK/files/lab-root-ca.key"

make_readme() {
cat <<EOF
Larchwood lab: your credentials (issued $(date +%F))
==========================================

These files are CREDENTIALS. You decrypted them from bundles/$BUNDLE_NAME with your SSH
private key. Never put the decrypted files into Git, GitLab, a chat, a ticket or a
screenshot, and never into a Docker image or a Helm values file that is committed. The
encrypted .tar.age in the onboarding project is the only form that may live in Git.
Keep this folder private:   chmod 700 ~/larchwood

kubeconfig
    Your kubectl access to the lab's Kubernetes: user "$TUSER", group "$GROUP",
    valid $DAYS days from the day it was issued (see below).
        export KUBECONFIG=\$HOME/larchwood/kubeconfig ; kubectl auth whoami
    The API is $API (the lab's PC, on the home Wi-Fi only).
    This kubeconfig is cluster-admin. The CEO's namespaces are fenced against accidents, and the
    no-manual-changes rule still applies: change the cluster through Git (GitOps), not by hand.
    Expires: see "Certificate expires" at the end of this file.

kubeconfig-bootstrap   (deprecated; normally absent)
    Break-glass: user "$BOOT_USER", group "$BOOT_GROUP", valid only $BOOT_HOURS hours. No longer
    needed, since "kubeconfig" is cluster-admin. If you have it, delete it and use "kubeconfig".

lab-root-ca.crt   lab-root-ca.key
    The lab's root CA ("Larchwood Lab Root CA", valid 10 years, name-constrained to
    lab.internal). A bootstrap exception: your cert-manager ClusterIssuer needs the CA key to
    sign the certificates for *.lw.lab.internal. Typical use, once:
      kubectl -n cert-manager create secret tls lab-root-ca --cert=lab-root-ca.crt --key=lab-root-ca.key
    ...then delete lab-root-ca.key from every place except that Secret.
    lab-root-ca.crt alone is public (the lab nodes already trust it; import it on your Mac to
    open https://*.lw.lab.internal without warnings). The KEY is the secret: whoever holds it can
    issue certificates the lab trusts.

README.txt
    This file.

Renewing
    Before the certificate expires, tell the lab owner. He re-runs the onboarding with --renew;
    you then update your copy of the onboarding project and decrypt again:
      cd <your clone of larchwood-stays/platform/onboarding> && git pull
      mkdir -p -m 700 ~/larchwood
      age -d -i ~/.ssh/id_ed25519 bundles/$BUNDLE_NAME | tar xv -C ~/larchwood
    An expired certificate cannot be renewed by you.

Contract with the lab
    names        *.lw.lab.internal (resolved by the lab's DNS; see homelab/README.md "Local DNS")
    HTTPS        the lab passes TLS for *.lw.lab.internal straight through to NodePort 30443
                 on every node: your gateway must listen there and terminate TLS itself
    registry     harbor.lw.lab.internal: the nodes' containerd already trusts the lab CA for it
EOF
}
make_readme | ssh "$WSL" "sudo -n tee $WORK/files/README.txt >/dev/null && sudo -n chmod 600 $WORK/files/README.txt"
ssh -n "$WSL" "sudo -n bash -c 'exp=\$(grep client-certificate-data $WORK/files/kubeconfig | awk \"{print \\\$2}\" | base64 -d | openssl x509 -noout -enddate | cut -d= -f2); printf \"\nCertificate expires: %s (kubeconfig)\n\" \"\$exp\" >> $WORK/files/README.txt'"
ssh "$WSL" "sudo -n tee $WORK/recipients.txt >/dev/null" <"$KEYS_FILE"
ssh -n "$WSL" "sudo -n bash -c 'set -e; umask 077; cd $WORK/files && tar -cf ../bundle.tar * && cd .. && age -R recipients.txt -o bundle.tar.age bundle.tar && ls -l bundle.tar.age'" | sed 's/^/    /'

say "5/5 only the encrypted file leaves the box"
mkdir -p -m 700 "$OUT_DIR"
ssh -n "$WSL" "sudo -n cat $WORK/bundle.tar.age" >"$OUT_DIR/$BUNDLE_NAME"
[[ -s $OUT_DIR/$BUNDLE_NAME ]] || die "the encrypted bundle did not arrive"
head -c 21 "$OUT_DIR/$BUNDLE_NAME" | grep -q '^age-encryption.org' || die "$OUT_DIR/$BUNDLE_NAME is not an age file"
chmod 600 "$OUT_DIR/$BUNDLE_NAME"
echo "    $OUT_DIR/$BUNDLE_NAME ($(wc -c <"$OUT_DIR/$BUNDLE_NAME" | tr -d ' ') bytes)"
# plaintext and CSRs are removed here (and again by the exit trap if anything above failed)
ssh -n "$WSL" "sudo -n bash -c 'cd $WORK && find . -type f -exec shred -u {} + ; cd / && rm -rf $WORK'" && WORK=""
for c in ${CSRS[@]+"${CSRS[@]}"}; do kc delete csr "$c" --ignore-not-found >/dev/null; done; CSRS=()
echo "    plaintext shredded on the box, CSR objects deleted"

if ((NO_COMMIT)); then
  echo; echo "done (--no-commit): nothing was written to GitLab."
  exit 0
fi

# --------------------------------------------------------------------------------------------
say "GitLab: bundles/$BUNDLE_NAME -> $GL_PATH"
if ! gl GET "projects/$(urlenc "$GL_PATH")" >/dev/null 2>&1; then
  gid=$(gl GET "groups/$(urlenc "$GL_GROUP")" | jget id)
  [[ -n $gid ]] || die "cannot find the GitLab group $GL_GROUP"
  gl POST projects --data-urlencode "name=$GL_PROJECT" --data-urlencode "path=$GL_PROJECT" \
    --data-urlencode "namespace_id=$gid" --data-urlencode "visibility=private" \
    --data-urlencode "initialize_with_readme=false" \
    --data-urlencode "description=Age-encrypted credential bundles for the Larchwood lab (only the trainee's SSH private key opens them)" >/dev/null
  echo "    created private project $GL_PATH"
  sleep 3
fi
CLONE=$LOCAL_TMP/clone
git clone -q "$GL_REMOTE" "$CLONE" 2>&1 | grep -v 'empty repository' || true
[[ -d $CLONE/.git ]] || die "git clone $GL_REMOTE failed (ssh alias gitlab-larchwood?)"
git -C "$CLONE" config user.name "$GL_IDENT_NAME"
git -C "$CLONE" config user.email "$COMMIT_EMAIL"
git -C "$CLONE" config commit.gpgsign false
git -C "$CLONE" checkout -q -B main
mkdir -p "$CLONE/bundles"
cp "$OUT_DIR/$BUNDLE_NAME" "$CLONE/bundles/$BUNDLE_NAME"
if [[ ! -f $CLONE/README.md ]]; then
cat >"$CLONE/README.md" <<'EOF'
# Larchwood onboarding

`bundles/<gitlab-username>.tar.age` holds a trainee's lab credentials (kubeconfig, lab CA, README),
encrypted with [age](https://age-encryption.org) to the SSH public key(s) on her GitLab profile.
**Only her SSH private key can open it.** Nobody else can, including the person who committed it.

## Open yours

```sh
mkdir -p -m 700 ~/larchwood
age -d -i ~/.ssh/id_ed25519 bundles/<gitlab-username>.tar.age | tar xv -C ~/larchwood
```

Replace `~/.ssh/id_ed25519` with the private key that matches a public key on your GitLab
profile. Install age with `brew install age` (macOS) or `apt install age`.

The decrypted files are credentials: never commit them anywhere. Read `~/larchwood/README.txt`.
To renew, ask the lab owner for a new bundle, `git pull`, and run the same command again.
EOF
fi
git -C "$CLONE" add README.md "bundles/$BUNDLE_NAME"
if git -C "$CLONE" diff --cached --quiet; then
  echo "    nothing to commit (identical bundle?)"
else
  git -C "$CLONE" commit -q -m "bundles/$BUNDLE_NAME: $( [[ $BUNDLE_EXISTS == yes ]] && echo renewed || echo issued ) $(date +%F)"
  git -C "$CLONE" push -q origin HEAD:main
  echo "    pushed: $(git -C "$CLONE" log -1 --format='%h %an <%ae>')"
fi
echo
echo "done. She decrypts with:"
echo "  git clone git@gitlab.com:$GL_PATH.git && cd $GL_PROJECT && mkdir -p -m 700 ~/larchwood"
echo "  age -d -i ~/.ssh/id_ed25519 bundles/$BUNDLE_NAME | tar xv -C ~/larchwood"
