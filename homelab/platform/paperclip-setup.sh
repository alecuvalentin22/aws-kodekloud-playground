#!/usr/bin/env bash
# Paperclip (apps/82-paperclip.yaml): the part that is not in git. Run from the Mac, in this repo.
#
#   homelab/platform/paperclip-setup.sh secrets   create Secret paperclip-secrets in ns paperclip
#                                                 (only if absent; never rotates anything)
#   homelab/platform/paperclip-setup.sh agents-token   create Secret agents-view-token (read-only `view` token of
#                                                 ServiceAccount agents-view; the controller fills it in)
#   homelab/platform/paperclip-setup.sh check     read-only: Secret keys present? pods ready?
#
# Secret keys (the repo is PUBLIC: values never appear in a file, argv or output):
#   POSTGRES_PASSWORD   random hex (URL-safe: it sits inside DATABASE_URL)
#   BETTER_AUTH_SECRET  random, 64 hex chars (signs the login sessions)
#   ANTHROPIC_API_KEY   read from ANTHROPIC_KEY_FILE (default ~/.config/larchwood/anthropic.key)
#                       for the claude_local agents; the file's content goes to kubectl by file
set -euo pipefail
cd "$(dirname "$0")/../.."
export KUBECONFIG="${KUBECONFIG:-$PWD/homelab/generated/rke2-lan.kubeconfig}"
NS=paperclip
KEYFILE="${ANTHROPIC_KEY_FILE:-$HOME/.config/larchwood/anthropic.key}"

case "${1:-check}" in
  secrets)
    if kubectl -n "$NS" get secret paperclip-secrets >/dev/null 2>&1; then
      echo "paperclip-secrets exists: left alone (delete it by hand to rotate, then restart both pods)"
      exit 0
    fi
    [ -s "$KEYFILE" ] || { echo "missing or empty $KEYFILE" >&2; exit 1; }
    kubectl get ns "$NS" >/dev/null 2>&1 || kubectl create ns "$NS" >/dev/null
    kubectl label ns "$NS" owner=ceo --overwrite >/dev/null
    tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT; chmod 700 "$tmp"
    umask 077
    openssl rand -hex 24 | tr -d '\n' > "$tmp/POSTGRES_PASSWORD"
    openssl rand -hex 32 | tr -d '\n' > "$tmp/BETTER_AUTH_SECRET"
    tr -d '\r\n' < "$KEYFILE" > "$tmp/ANTHROPIC_API_KEY"
    kubectl -n "$NS" create secret generic paperclip-secrets \
      --from-file=POSTGRES_PASSWORD="$tmp/POSTGRES_PASSWORD" \
      --from-file=BETTER_AUTH_SECRET="$tmp/BETTER_AUTH_SECRET" \
      --from-file=ANTHROPIC_API_KEY="$tmp/ANTHROPIC_API_KEY" >/dev/null
    echo "created paperclip-secrets (3 keys)"
    ;;
  agents-token)
    kubectl -n "$NS" get sa agents-view >/dev/null || { echo "ServiceAccount agents-view missing: let Argo sync app paperclip first" >&2; exit 1; }
    if kubectl -n "$NS" get secret agents-view-token >/dev/null 2>&1; then echo "agents-view-token exists: left alone"; exit 0; fi
    kubectl -n "$NS" apply -f - >/dev/null <<'YAML'
apiVersion: v1
kind: Secret
metadata:
  name: agents-view-token
  annotations: {kubernetes.io/service-account.name: agents-view}
type: kubernetes.io/service-account-token
YAML
    echo "created agents-view-token (the controller fills in the token)"
    ;;
  check)
    # key NAMES only, never the values
    kubectl -n "$NS" get secret paperclip-secrets -o json 2>/dev/null \
      | python3 -c 'import sys,json; print("secret keys:", ", ".join(sorted(json.load(sys.stdin)["data"])))' \
      || echo "no Secret paperclip-secrets"
    kubectl -n "$NS" get pods 2>&1 | head -5
    ;;
  *) sed -n '2,13p' "$0"; exit 2 ;;
esac
