# Argo CD on the home-lab RKE2 cluster

Version: **v3.6.6** (upgraded from v3.5.2, see [Upgrade 3.5 to 3.6](#upgrade-35-to-36)), pinned as `ARGOCD_VERSION` in [`versions.env`](../../versions.env).
Installed from the official manifest for exactly that tag, with server-side
apply (Argo CD's CRDs are too large for client-side apply's annotation).

## Install

Needs the kube tunnel (below) and `KUBECONFIG=homelab/generated/rke2.kubeconfig`.

```bash
. <(grep '^ARGOCD_VERSION=' versions.env | sed 's/ *#.*//')
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/$ARGOCD_VERSION/manifests/install.yaml
kubectl -n argocd rollout status deploy,sts --timeout=300s
kubectl apply --server-side --field-manager=homelab-argocd -k homelab/argocd   # ingress + argocd-cm health check

kubectl -n argocd get deploy argocd-server -o jsonpath='{..image}'   # quay.io/argoproj/argocd:v3.6.6
```

## Upgrade 3.5 to 3.6

Order matters: first the version, then (separately) the config that changes how
resources are owned. Needs `KUBECONFIG=homelab/generated/rke2-lan.kubeconfig`, and
the new commits pushed (the apps sync from `origin/feat/playground`).

```bash
. <(grep '^ARGOCD_VERSION=' versions.env | sed 's/ *#.*//')          # v3.6.6
# 1. the version: server-side, CRDs included (they grew; client-side apply cannot)
kubectl apply -n argocd --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/$ARGOCD_VERSION/manifests/install.yaml
kubectl -n argocd rollout status deploy,sts --timeout=300s
kubectl -n argocd get deploy,sts -o jsonpath='{..image}' | tr ' ' '\n' | sort -u   # argocd:v3.6.6, dex v2.46.0, redis 8.10.1
kubectl -n argocd get applications          # all 15 Synced/Healthy before going on
# 2. our config (argocd-cm: installationID + tracking method, health Lua, ingress, rbac)
kubectl apply --server-side --field-manager=homelab-argocd -k homelab/argocd
kubectl -n argocd rollout restart deploy/argocd-server sts/argocd-application-controller
kubectl -n argocd get applications -w       # OutOfSync for a minute while it re-stamps, then Synced
```

What 3.6 changes that touches this lab (from the 3.5 to 3.6 upgrade notes and a diff of
the two `install.yaml` files):

- **No breaking change for this setup.** The breaking items are OpenTelemetry (we run
  none), `argocd app diff --local` default include paths (CLI only), and
  `resource.selectors` (we set none).
- Server-Side Apply now implies Server-Side Diff (we already set `ServerSideDiff=true`
  on every Application): no change, but diffs are dry-run applies and run through
  admission, so a rejecting webhook or policy shows as a diff error.
- `install.yaml` differences: the application-controller gets a headless Service,
  its ClusterRole gains `update` on `*/finalizers`, Dex v2.45.1 to v2.46.0, Redis
  8.2.3 to 8.10.1 (cache only, nothing persistent), bitbucket SSH host keys.
- New in this commit: `installationID: homelab` and `application.resourceTrackingMethod:
  annotation` (already the live method) in `argocd-cm.yaml`. Needed because a second Argo
  CD (`lw-argocd`) will share the cluster and its CRDs. Every resource this instance
  manages gets `argocd.argoproj.io/installation-id: homelab`; resources without it are
  ignored by this instance, hence the one-time OutOfSync wave in step 2.
- Rollback of step 1: apply the old manifest the same way (`ARGOCD_VERSION=v3.5.2`);
  untested here: CRDs are normally only extended, so 3.5 should run on the 3.6 CRDs, but
  after the apps have re-stamped (step 2) a rollback is a cluster-state question too.

## Application health check (what makes sync waves gate)

`install.yaml` ships no health assessment for `argoproj.io/Application` (removed in
Argo CD 1.8). Without one, every child Application of `homelab-platform` counts as
Healthy the moment it exists, so wave 1 does not wait for wave 0 and the
`argocd.argoproj.io/sync-wave` annotations in `homelab/platform/apps/` order the
*creation* of Applications but gate nothing. [`argocd-cm.yaml`](argocd-cm.yaml) adds the
Lua from the Argo CD docs ("Resource Health" > "Argocd App") as
`resource.customizations.health.argoproj.io_Application`: a child is as healthy as its
own `status.health`, and Progressing until it has one.

It is a partial ConfigMap with only that key, applied server-side under its own field
manager, so reapplying `install.yaml` with `--force-conflicts` neither removes it nor
fights over `argocd-cm`. Reapply (idempotent; the Mac needs the kube tunnel):

```bash
kubectl apply --server-side --field-manager=homelab-argocd -k homelab/argocd
kubectl -n argocd get cm argocd-cm -o jsonpath='{.data}' | grep -c argoproj.io_Application   # 1
```

A consequence: the root app is now only Healthy when every wave is, so a failing
last-wave app (Artifactory) shows `homelab-platform` as Degraded/Progressing.

## Reach the UI from the Mac

The VMs sit on the Incus bridge inside WSL, which nothing outside the PC can
route to. Forward the ingress port through the same SSH chain, then browse to
the nip.io name (it resolves to 127.0.0.1, so the tunnel is the way in):

```bash
ssh -f -N -L 8443:10.77.0.31:443 homelab-1-wsl
open https://argocd.127.0.0.1.nip.io:8443/          # self-signed cert: accept it
curl -sk -o /dev/null -w '%{http_code}\n' https://argocd.127.0.0.1.nip.io:8443/   # 200
pkill -f 'ssh -f -N -L 8443:10.77.0.31:443'          # stop the tunnel
```

[`ingress.yaml`](ingress.yaml): host `argocd.127.0.0.1.nip.io`,
`ingressClassName: nginx`, `backend-protocol: HTTPS` (argocd-server serves TLS).

## Initial admin password (never printed)

User `admin`. Straight to the clipboard, so it never lands in a terminal or log:

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d | pbcopy
```

Change it after the first login, then delete the secret
(`kubectl -n argocd delete secret argocd-initial-admin-secret`).
