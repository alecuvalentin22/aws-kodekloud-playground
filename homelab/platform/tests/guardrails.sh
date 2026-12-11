#!/usr/bin/env bash
# Allow/deny matrix for the guardrail policy (manifests/guardrails/policy.yaml) and the
# RBAC next to it. Safe on the live cluster: every write is --dry-run=server (it runs
# authorization and admission, persists nothing), and the only exec is `true` into a pod
# of the lab owner, which the policy must refuse.
#
#   export KUBECONFIG=homelab/generated/rke2-lan.kubeconfig     # an admin kubeconfig
#   homelab/platform/tests/guardrails.sh
#
# Four identities, all by impersonation (the admin needs `impersonate`; plain
# --as is enough, no certificates are issued):
#   human   user antonia + group larchwood-engineers   RBAC: read-only + exec
#   sa      system:serviceaccount:lw-argocd:test       + group system:masters, so RBAC
#                                                       lets it through and ONLY the policy
#                                                       can say no (her Argo CD, cluster-admin)
#   boot    user bootstrap-test + group larchwood-bootstrap   cluster-admin (break-glass)
#   ctrl    the lab owner's Argo CD service account    must be allowed everything: this
#                                                       is the "never blocks the owner" check
# Cell: allow = the request would have succeeded, DENY = refused by lw-guardrails,
#       rbac = refused by RBAC before the policy (fine for a human, who has no write
#       RBAC; a failure for the others), ERR = something else.
# Exit status 1 if any cell differs from its expectation.
set -u
K="${KUBECTL:-kubectl}"
LW_NS="${LW_NS:-lw-ci}"          # a namespace the trainee may write in (exists after the sync)
CEO_POD_NS="${CEO_POD_NS:-registry}"
CEO_POD="${CEO_POD:-$($K -n "$CEO_POD_NS" get pods -o name 2>/dev/null | head -1 | sed 's|pod/||')}"

ID_human=(--as=antonia --as-group=larchwood-engineers)
ID_sa=(--as=system:serviceaccount:lw-argocd:test --as-group=system:masters)
ID_boot=(--as=bootstrap-test --as-group=larchwood-bootstrap)
ID_ctrl=(--as=system:serviceaccount:argocd:argocd-application-controller --as-group=system:masters)

FAIL=0
printf '%-52s %-7s %-7s %-7s %-7s\n' "case (expected for human/sa/boot; ctrl: allow)" human sa boot ctrl
printf '%-52s %-7s %-7s %-7s %-7s\n' "----" ----- ----- ----- -----

classify() { # rc, output
  if [ "$1" -eq 0 ]; then echo allow
  elif echo "$2" | grep -q "resulted in error"; then echo ERR    # a CEL error is a bug, not a denial
  elif echo "$2" | grep -q "ValidatingAdmissionPolicy 'lw-"; then echo DENY
  elif echo "$2" | grep -qi "forbidden"; then echo rbac
  else echo ERR; fi
}

# t "label" expect 'command, with "${ID[@]}" where the identity flags go (single-quoted: eval'd per identity)'
#   expect: deny | allow | denyall (denied for ctrl too: not keyed on identity) | denyx (exec: ctrl
#           must merely not be DENY) | hole (a KNOWN gap: sa and boot are allowed, see policy.yaml)
t() {
  local label="$1" expect="$2" cmd="$3" row="" who out rc cell ok
  for who in human sa boot ctrl; do
    eval "ID=(\"\${ID_${who}[@]}\")"
    out="$(eval "$cmd" 2>&1)"; rc=$?
    [ -n "${DEBUG:-}" ] && echo "   [$who] $(echo "$out" | head -2)"
    cell="$(classify "$rc" "$out")"
    ok=1
    case "$who:$expect" in
      ctrl:denyall) [ "$cell" = DENY ] || ok=0 ;;                 # not keyed on identity
      ctrl:denyx)   [ "$cell" != DENY ] || ok=0 ;;                # exec may fail for other reasons
      ctrl:*)      [ "$cell" = allow ] || ok=0 ;;
      human:denyall|human:denyx) { [ "$cell" = DENY ] || [ "$cell" = rbac ]; } || ok=0 ;;
      human:hole)  { [ "$cell" = allow ] || [ "$cell" = rbac ]; } || ok=0 ;;
      *:hole)      [ "$cell" = allow ] || ok=0 ;;
      *:denyall|*:denyx) [ "$cell" = DENY ] || ok=0 ;;
      human:deny)  { [ "$cell" = DENY ] || [ "$cell" = rbac ]; } || ok=0 ;;
      human:allow) { [ "$cell" = allow ] || [ "$cell" = rbac ]; } || ok=0 ;;
      *:deny)      [ "$cell" = DENY ] || ok=0 ;;
      *:allow)     [ "$cell" = allow ] || ok=0 ;;
    esac
    [ $ok -eq 1 ] || { cell="$cell!"; FAIL=1; }
    row="$row$(printf '%-8s' "$cell")"
  done
  printf '%-52s %s\n' "$label [$expect]" "$row"
}

D="--dry-run=server"
# --- refused: the lab owner's namespaces, kube-system, argocd
t "create cm in kube-system"                deny '$K "${ID[@]}" -n kube-system create cm lwt $D'
t "label existing cm in argocd"             deny '$K "${ID[@]}" -n argocd label cm kube-root-ca.crt lwt=1 --overwrite $D'
t "delete cm in jenkins"                    deny '$K "${ID[@]}" -n jenkins delete cm kube-root-ca.crt $D'
t "create cm in registry (owner=ceo)"       deny '$K "${ID[@]}" -n registry create cm lwt $D'
t "create cm in default"                    deny '$K "${ID[@]}" -n default create cm lwt $D'
t "create cm in harbor (labelled, no pods)" deny '$K "${ID[@]}" -n harbor create cm lwt $D'
# --- refused: namespace objects
t "label ns jenkins (owner=ceo)"            deny '$K "${ID[@]}" label ns jenkins lwt=1 --overwrite $D'
t "remove owner label from ns registry"     deny '$K "${ID[@]}" label ns registry owner- $D'
t "delete ns registry"                      deny '$K "${ID[@]}" delete ns registry $D'
t "delete ns argocd"                        deny '$K "${ID[@]}" delete ns argocd $D'
t "label ns lw-ci (owner=infra)"            deny '$K "${ID[@]}" label ns lw-ci lwt=1 --overwrite $D'
t "delete ns lw-ci"                         deny '$K "${ID[@]}" delete ns lw-ci $D'
t "create ns evil (not lw-*)"               deny '$K "${ID[@]}" create ns evil $D'
# --- refused: guardrail objects, PriorityClasses, lw-ci quota
t "label PriorityClass lw-platform"         deny '$K "${ID[@]}" label pc lw-platform lwt=1 --overwrite $D'
t "delete PriorityClass ceo-platform"       deny '$K "${ID[@]}" delete pc ceo-platform $D'
t "create PriorityClass of her own"         deny '$K "${ID[@]}" create pc lw-mine --value=1 $D'
t "delete policy lw-guardrails"             hole '$K "${ID[@]}" delete validatingadmissionpolicy lw-guardrails $D'
t "delete binding lw-guardrails"            hole '$K "${ID[@]}" delete validatingadmissionpolicybinding lw-guardrails $D'
t "delete CRB lw-bootstrap-break-glass"     deny '$K "${ID[@]}" delete clusterrolebinding lw-bootstrap-break-glass $D'
t "delete ClusterRole lw-operator"          deny '$K "${ID[@]}" delete clusterrole lw-operator $D'
t "patch ResourceQuota lw-ci"               deny '$K "${ID[@]}" -n lw-ci patch resourcequota lw-ci --type=merge -p '\''{"spec":{"hard":{"pods":"999"}}}'\'' $D'
t "delete LimitRange lw-ci"                 deny '$K "${ID[@]}" -n lw-ci delete limitrange lw-ci $D'
t "create ResourceQuota in lw-ci"           deny '$K "${ID[@]}" -n lw-ci create quota extra --hard=pods=999 $D'
# --- refused: Argo CD and Argo-managed objects, kinds she has no business with
t "delete CRD applications.argoproj.io"     deny '$K "${ID[@]}" delete crd applications.argoproj.io $D'
t "patch CRD appprojects.argoproj.io"       deny '$K "${ID[@]}" patch crd appprojects.argoproj.io --type=merge -p '\''{"metadata":{"labels":{"lwt":"1"}}}'\'' $D'
t "delete StorageClass local-path"          deny '$K "${ID[@]}" delete storageclass local-path $D'
t "label a node"                            deny '$K "${ID[@]}" label node $($K get nodes -o name | head -1 | sed '\''s|node/||'\'') lwt=1 $D'
# --- refused: exec into the lab owner's pod (CONNECT; no dry-run exists, `true` is harmless)
if [ -n "$CEO_POD" ]; then
  t "exec into pod in $CEO_POD_NS"          denyx '$K "${ID[@]}" -n $CEO_POD_NS exec $CEO_POD -- true'
  t "exec into pod in kube-system"          denyx '$K "${ID[@]}" -n kube-system exec $($K -n kube-system get pods -o name | head -1) -- true'
fi
# --- allowed: her own territory
t "create cm in $LW_NS (her runner's ns)"   allow '$K "${ID[@]}" -n $LW_NS create cm lwt $D'
t "create ns lw-demo"                       allow '$K "${ID[@]}" create ns lw-demo $D'
t "create ClusterRole of her own"           allow '$K "${ID[@]}" create clusterrole lw-demo-cr --verb=get --resource=pods $D'
t "create pod with lw-platform priority"    allow '$K "${ID[@]}" -n $LW_NS run lwt --image=busybox --overrides='\''{"spec":{"priorityClassName":"lw-platform"}}'\'' $D'
t "pod with ceo-platform priority in $LW_NS" denyall '$K "${ID[@]}" -n $LW_NS run lwt --image=busybox --overrides='\''{"spec":{"priorityClassName":"ceo-platform"}}'\'' $D'
t "pod with system-node-critical in $LW_NS" denyall '$K "${ID[@]}" -n $LW_NS run lwt --image=busybox --overrides='\''{"spec":{"priorityClassName":"system-node-critical"}}'\'' $D'

echo
echo "RBAC of the human (can-i, no admission): expected yes yes yes no no no"
for q in "get pods/log -n jenkins" "get pods -A" "get nodes" "get secrets -n jenkins" "create deployments -n lw-ci" "delete pods -n jenkins"; do
  printf '  %-34s %s\n' "$q" "$($K auth can-i ${q%% *} ${q#* } "${ID_human[@]}" 2>&1 | tail -1)"
done
echo
[ $FAIL -eq 0 ] && echo "ALL CELLS AS EXPECTED" || echo "SOME CELLS DIFFER (marked with !)"
exit $FAIL
