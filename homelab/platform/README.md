# Home-lab platform (Argo CD app-of-apps)

The on-prem counterpart of `gitops/platform/` + `ci/`: the same tools (Jenkins,
Artifactory, Backstage, kube-prometheus-stack), declared as Argo CD
Applications for the **RKE2 cluster on the Incus VMs** (`rke2-s1` 10.77.0.31,
`rke2-a1` .32, `rke2-a2` .33), reusing the EKS work instead of redoing it.

> **Status: deployed and running on the RKE2 cluster since 2026-10-16** (all nine
> Applications Synced + Healthy). **Changes of 2026-12-11 (Day 0, make room for Harbor):
> Artifactory is removed; Plane, Backstage and Jenkins are paused, data kept; guardrails for the trainee's platform; lab.internal in pods.
> See [Day 0 changes](#day-0-changes-2026-12-11).** The sections below that describe
> Artifactory, or how Plane/Backstage behave while running, are the record of
> 2026-10-16/17 and are kept as such. What was checked, and what was not, is in
> [Verified](#verified-2026-10-16) and [Not verified yet](#not-verified-yet).

## Layout

```
homelab/platform/
  project.yaml                 AppProject "homelab" (applied by hand with root.yaml)
  root.yaml                    the app-of-apps; watches apps/ on feat/playground
  apps/                        one Application per component (sync-wave annotated)
  values/                      Helm values, pulled in via Argo multiple sources ($values)
  manifests/                   plain manifests for things with no chart (registry, RBAC)
```

## Day 0 changes (2026-12-11)

Made room on three 12 GiB nodes (requests were 30-41 % of RAM, but Artifactory's JVMs
alone use ~4.4 GiB) for Harbor and the new work.

| Change | How | Undo |
|---|---|---|
| **Artifactory removed** | `apps/50-artifactory.yaml` and `values/artifactory.yaml` deleted, its Ingress left `lan-ingress`, its two uptime Probes and its Homepage tile deleted. Done in two pushes: first a commit adding `resources-finalizer.argocd.argoproj.io` to the child (it had none, so deleting the file would have orphaned the running pods), then the deletion. Not undone by design (Harbor replaces it); the playground's Artifactory exercise stays in git but has nothing to talk to. | `git show <removal-sha>^:homelab/platform/apps/50-artifactory.yaml` and the values file; needs the three `artifactory` Secrets (`secrets.sh`) |
| **Backstage paused** | `values/backstage.yaml`: `backstage.replicas: 0` (the chart renders it as is). No PVC (SQLite in memory), nothing to lose. The Service/Ingress stay, so the URL answers 503. Homepage tile says paused, no status dot. | set `replicas: 1` (or delete the line) |
| **Plane paused** | The plane-ce 1.8.4 chart **cannot** scale to 0: every Deployment is `replicas: {{ .Values.x.replicas \| default 1 }}` (so `0` renders as 1) and the four StatefulSets (pgdb, redis, rabbitmq, minio) have no replica key. So `apps/80-plane.yaml` points at the LimitRange manifests only (`manifests/plane`); Argo prunes every workload, Service, Job and the Ingress. The four PVCs (data) and the five hand-made Secrets are not Argo-tracked, so they stay; the namespace stays. Resuming re-binds the same PVCs by name. | in `apps/80-plane.yaml` swap the two `sources:` blocks back (the original is kept in the file as a comment), or `git revert` the pause commit. Plane takes ~3-5 min; the migrate/bucket Jobs run again (idempotent) |
| **Jenkins paused** (Day 0 part 2) | `values/jenkins.yaml`: `controller.replicas: 0` (the chart's own maintenance mode, one switch). StatefulSet, PVC (jobs, credentials, history), Service and Ingress stay, so the URL answers 503. Frees 1 GiB + 250m of requests (~0.8 GiB used). Homepage tile says paused, no status dot. The two Jenkins uptime Probes stay and will show red. **Playground drill 21 (node-died) needs this Jenkins**: resume it before running that drill. | set `replicas: 1` and restore the three commented lines of the Jenkins tile in `manifests/homepage/config/services.yaml` |

Do **not** `kubectl delete ns plane`: the StorageClass reclaim policy is `Delete`, so the
data goes with the PVCs.

## Guardrails for the Larchwood platform (Day 0 part 2)

A trainee (kube user `antonia`, group `larchwood-engineers`) runs her own platform on this
cluster in namespaces `lw-*`: her own Argo CD in `lw-argocd` (`crds.install=false`, own
`installationID`), operators, Harbor-like tools, a CI runner in `lw-ci`. The lab owner's
apps must survive her mistakes. Everything is in
[`manifests/guardrails/`](manifests/guardrails) (Application `01-guardrails`, wave -1).

| File | What |
|---|---|
| `namespaces.yaml` | `owner=ceo` on every namespace of the lab owner, by server-side apply (only the label, `Prune=false,Delete=false`). `homepage` and `demo-ci` get it in their own manifests; `harbor` is created empty now. A NEW lab namespace: add it there |
| `priorityclasses.yaml` | `ceo-platform` 1000000 (opt in per workload), `lw-platform` -100, `lw-ci` -1000 + `preemptionPolicy: Never`. Existing workloads have no class = 0, so hers sit **below** them and can never preempt them. Nothing of the lab owner's was changed (a class on Prometheus/Argo CD means a restart); adopt `ceo-platform` per chart value when wanted |
| `lw-ci.yaml` | namespace `lw-ci` (`owner=infra`), ResourceQuota 4 CPU / 8 GiB (requests = limits), 20 pods, LimitRange defaults. Her runner goes here with `priorityClassName: lw-ci` |
| `rbac.yaml` | one ClusterRoleBinding: group `larchwood-engineers` = built-in `cluster-admin` (decision of the lab owner, 2026-12-11: "full autonomy"). The old read-only roles, `lw-operator` and the `larchwood-bootstrap` break-glass binding are gone |
| `policy.yaml` | the ValidatingAdmissionPolicy `lw-guardrails` (+ `lw-pod-priority`) |

**She is cluster-admin; the fence is an accident guard, not a security boundary.** RBAC lets her
do anything (including reading every Secret and impersonating). The policy below only stops
mistakes against the lab owner's tools. The safety net: etcd snapshots every 6 h (copied off the
node), and the lab owner's Argo CD self-heals every app it manages (RBAC and policy included).
The "no manual changes in `lw-*`" rule is an agreement, checked by detection in her accept jobs.

**Policy.** Only requests from `antonia`, the groups `larchwood-engineers` / `larchwood-bootstrap`
and service accounts of namespaces `lw-*` are ever evaluated; the lab owner's Argo CD, the
controllers, kubelets and `system:admin` never reach a rule. For those identities it refuses
create/update/delete (and exec/attach/port-forward) on: anything labelled `owner=ceo`; anything
stamped `argocd.argoproj.io/installation-id: homelab` (all Argo-managed objects, after the
`installationID` step); every namespaced object outside `lw-*` (kube-system, argocd, all the lab
owner's namespaces) and in any `lw-*` namespace labelled `owner=ceo`; Namespace objects other than
new `lw-*` ones; quota/limit ranges of `lw-ci`; nodes, PVs, StorageClasses, PriorityClasses,
IngressClasses, RuntimeClasses and the admission policies; and any `argoproj.io` CRD.
`lw-pod-priority` (not identity-keyed, `lw-*` pods only) refuses `ceo-platform` and `system-*`.
The matrix, run on a throwaway kind 1.33 cluster before it ever touched this one:
[`tests/guardrails.sh`](tests/guardrails.sh) (safe on the live cluster: dry-run only).

**Trade-offs and holes.**
- Admission policies cannot guard their own objects (measured): she, as cluster-admin, can delete
  `lw-guardrails`; selfHeal restores it. She can also impersonate `system:admin`, which no identity
  rule sees. RBAC cannot express "admin except these", so the guard only stops accidents.
  `tests/guardrails.sh` shows both as known holes.
- kube-system is closed to her: operators that elect leaders there (cert-manager's default) must
  be pointed at their own namespace. Her Helm release must not be called `argocd` (it would
  collide with ClusterRoles `argocd-*`; the policy would refuse the update, not adopt them).
- Cluster-scoped objects of the lab owner that are neither labelled nor Argo-stamped (RKE2's own
  ClusterRoles) are NOT protected: she is cluster-admin and needs ClusterRoles and CRDs of her own, so those kinds stay open.
- A pod of hers without `priorityClassName` has priority 0, equal to his; she must set `lw-platform`.

**Local DNS in pods.** `02-cluster-dns` forwards `lab.internal` to `192.168.0.23:5300` from the
cluster CoreDNS, so `http://argocd.lab.internal` resolves (to the PC's LAN address) inside pods.
Check after the sync, from a pod (first confirm pods can reach the PC's LAN address on 5300 and 80):
`kubectl run dnstest --rm -it --restart=Never --image=busybox:1.37 -- nslookup argocd.lab.internal`.
It stops resolving while the lab sleeps, like on the Macs.

## What is deployed

The "JD line" column uses the wording of the README's requirements table and
`docs/ci-track.md` ("Jenkins pipelines, reusable pipeline code, AWS, EKS and
Docker"); the job description itself is not in the repo.

| Wave | App (file) | What it is | Pin | JD line it serves |
|---|---|---|---|---|
| - | Argo CD (installed by hand from the official manifest, see [`../argocd/README.md`](../argocd/README.md); not managed by this tree) | the GitOps controller | app v3.6.6 (`ARGOCD_VERSION`), `installationID: homelab` | GitOps / declarative delivery |
| -1 | `01-guardrails` | owner=ceo labels, PriorityClasses, namespace `lw-ci` + quota, RBAC and the admission policy for the trainee ([Guardrails](#guardrails-for-the-larchwood-platform-day-0-part-2)) | n/a (plain manifests, K8s 1.33 ValidatingAdmissionPolicy) | least privilege / multi-tenancy |
| 1 | `02-cluster-dns` | `*.lab.internal` resolvable from pods: HelmChartConfig for `rke2-coredns` | n/a | DNS / cluster add-on config |
| 0 | `00-local-path-storage` | default, node-local StorageClass (RKE2 has none) | **v0.0.37, released 2026-08-05** | Kubernetes storage / stateful workloads |
| 2 | `20-kube-prometheus-stack` | Prometheus + Alertmanager + Grafana | chart 88.6.2 (`KPS_VERSION`) | Monitoring / observability |
| 3 | `30-registry` | plain `registry:3` for CI images | **registry 3.1.1, pushed 2026-09-21** | Docker image build + push |
| 3 | `31-jenkins-rbac` | agent ServiceAccount, deploy rights in `demo-ci` only | n/a | least-privilege CI |
| 3 | `32-jenkins` | Jenkins, JCasC, shared library, `demo-api` multibranch job | chart 5.9.68 (`JENKINS_CHART`) | Jenkins pipelines, reusable pipeline code, branching workflows |
| 3 | `34-backstage-rbac` | read-only SA for Backstage's Kubernetes tab | n/a | developer portal |
| 4 | `40-backstage` | **PAUSED 2026-12-11 (`backstage.replicas: 0`)**. Backstage, catalog from this repo | chart 2.10.2 (`BACKSTAGE_CHART`), image 1.55.2 (`BACKSTAGE_IMAGE`) | developer portal / service catalog |
| 5 | ~~`50-artifactory`~~ | **removed 2026-12-11, Harbor replaces it** (file and `values/artifactory.yaml` are in git history, last in the parent of the removal commit) | was chart 107.161.26 | Artifact management |
| 3 | `70-blackbox-exporter` | prober for the uptime dashboards | chart 11.19.1 (**2026-09-24**), image v0.28.0 (**2025-12-06**) | Monitoring / observability |
| 4 | `72-monitoring` | uptime Probes, Argo CD ServiceMonitors, Grafana dashboards (folder "Home lab") | n/a (kustomize) | Monitoring / observability |
| 7 | `74-homepage` | start page at `http://192.168.0.23/` | Homepage v2.4.0 (**2026-09-17**) | developer portal / front door |
| 8 | `80-plane` | **PAUSED 2026-12-11 (chart source swapped for the LimitRange only; PVCs kept)**. Plane CE, the Jira-like tracker for the interview drills ([Tracker (Plane)](#tracker-plane)) | chart plane-ce 1.8.4 (**2026-09-29**), Plane v1.4.2 (**2026-08-23**) | working from tickets (Jira) |
| 8 | `82-paperclip` | Paperclip (MIT), the pilot virtual team for the Larchwood training program: server + Postgres 17 as plain StatefulSets, namespace `paperclip` (`owner=ceo`), http://paperclip.lab.internal ([Paperclip](#paperclip)) | image 2026.1207.0 (`PAPERCLIP_VERSION`, release 2026-12-08) | AI-assisted team, agent orchestration |
| 9 | `90-demo-api-helm` | demo-api from its **own** Helm chart (`ci/apps/demo-api/chart/demo-api`, `values-staging.yaml`) into namespace `demo-helm`; Argo renders it (`helm list` is empty). See the chart's README | n/a (chart 0.1.0, image `main-488bac7e-3`) | packaging your own app with Helm, GitOps |

Every chart version is the one in `versions.env`. The two pins that
`versions.env` does not have were looked up on 2026-10-16:

- **local-path-provisioner v0.0.37**, GitHub release dated 2026-08-05 (newest
  non-prerelease; v0.0.36 is 2026-05-08). It has no Helm repository, so Argo
  pulls the chart from the git tag `v0.0.37`, path `deploy/chart/local-path-provisioner`.
- **registry 3.1.1**, Docker Hub `library/registry`, pushed 2026-09-21. 3.1.2
  (2026-09-29) exists but is under two weeks old.

### Sync-wave order

`root.yaml` creates the children; the `argocd.argoproj.io/sync-wave` annotation
on each child orders them, and Argo waits for a wave to be Healthy before
starting the next -- **but only because of a health check added on 2026-10-16**:
`install.yaml` has none for `argoproj.io/Application` (removed in Argo CD 1.8), so
without it every child is "Healthy" the moment it exists and the annotations order
nothing. It lives in [`../argocd/argocd-cm.yaml`](../argocd/argocd-cm.yaml); after it
was applied the root app went Degraded while Artifactory was, and Healthy when it was:

```
0 storage -> 2 observability -> 3 CI tools -> 4 portal -> 5 Artifactory (gone since 2026-12-11)
```

Everything with a PVC needs wave 0. Wave 2 goes before 3 so the CRDs exist
(and Prometheus is up) before anything ships a ServiceMonitor. Backstage
(wave 4) comes after the CI tools its catalog describes. **Artifactory is the
last wave (5)** because it is the slowest to start and the likeliest to fail:
Argo waits for a wave to be Healthy before starting the next, so as wave 3 it
would have held Backstage back. (There is no wave 1: it used to hold an
ingress-nginx `HelmChartConfig`, removed on 2026-10-16: nothing in this stack
needs a cluster-wide ingress setting. The one large-body Ingress, Artifactory's,
carries its own `proxy-body-size` annotation, and the registry is reached by
NodePort, not through the Ingress.)

### Decisions worth knowing

**Registry for Jenkins images: a plain in-cluster `registry:3`, not Artifactory.**
(Artifactory was removed on 2026-12-11; Harbor replaces it. The reasoning below is the
2026-10 record.) Artifactory OSS has no Docker/OCI repository type (that is JFrog Container
Registry or Artifactory Pro). So `PLATFORM_REGISTRY=10.77.0.31:30500` and
`PLATFORM_REGISTRY_INSECURE=true` are set as Jenkins global env vars in JCasC
(`values/jenkins.yaml`). `ci/shared-library/vars/standardPipeline.groovy` already
resolves the registry from `PLATFORM_REGISTRY` and `buildImage.groovy` already
adds `registry.insecure=true` on the BuildKit push, so the library needs no
change. The address is a **node IP + NodePort**, not a Service DNS name,
because the same string is used by node-level containerd to pull the image
into the `demo-api` pod, and containerd cannot resolve cluster DNS. That makes
step 0 below mandatory.

**No cert-manager.** ingress-nginx serves its built-in self-signed
certificate. The browser warns once per host, then treats the page as a secure
context (which Backstage needs). That is the "self-signed cert" of wave 1; no
extra pods.

**(Removed 2026-12-11) Artifactory ran as the chart wants, not as the EKS Deployment did.** From
7.161.x the chart refuses `splitServicesToContainers: false`, so it is a
7-container StatefulSet + 2 small Deployments (frontend, jfbus) + PostgreSQL,
not one container on Derby. See the long comments in `values/artifactory.yaml`
(in git history) for the memory reasoning. OSS limits, tried on 2026-10-16 (see Verified): generic and
Maven (a Maven remote cached `junit-4.13.2.pom` from Maven Central) work. The UI endpoint
will *create* PyPI, npm and Docker repository entries, but the PyPI index route
(`/artifactory/api/pypi/<repo>/simple/`) answers 404 and `pip download` finds no versions,
so do not rely on PyPI (or npm/Docker, untested beyond creation) on OSS.

**Argo CD is installed once, by hand, from the official manifest, and is not
managed by this tree.** An earlier draft of this directory also carried a Helm
install of Argo CD (`values/argocd.yaml`) and an optional Application to make it
self-managing; both were removed so there is exactly one install. A self-managing
Application for the *manifest* install would need its own kustomization over the
upstream `install.yaml` plus `homelab/argocd/ingress.yaml`, ignore the Secrets
Argo fills at runtime, and would restart the controller applying it; that is a
new, untested design, not a rename, so it was not kept.

## Sizing

**Measured 2026-10-16**, `kubectl top pods -A` / `kubectl top nodes` (metrics-server) on
the running cluster, ~25 min after the last full restart, so JVMs have had their warm-up
but not hours of load (Jenkins in particular grows; Prometheus holds under an hour of
data). Request/limit columns are what the pods actually declare (`kubectl get pods -o json`).

Budget: 3 VMs x 12225508 Ki = **35.0 GiB allocatable** (capacity == allocatable: the kubelet
reserves nothing, so this is also the ceiling the kernel will OOM against).

| Component | Measured | Memory request | Memory limit | PVC (local-path) |
|---|---|---|---|---|
| RKE2 itself (apiserver 792, canal 589, ingress-nginx x3 379, coredns 150, metrics-server, etcd, kube-proxy x3, controllers) | 2430 Mi | 3174 Mi | 320 Mi | - |
| Argo CD (controller 305, repo-server 135, server 123, dex 114, redis 30, notifications 26, applicationset 23: **7 pods, none declares requests or limits**) | 764 Mi | 0 | none | - |
| local-path-provisioner | 50 Mi | 32 Mi | 128 Mi | - |
| kube-prometheus-stack (Grafana 3 containers 510 (399 when re-measured after its restart for the dashboards), Prometheus 357 (399 with the 21 probes and Argo CD scraped), operator 75, node-exporter x3 72, Alertmanager 56, KSM 18) | 1114 Mi | 1336 Mi | 2880 Mi | 8 + 1 + 1 Gi |
| registry | 52 Mi | 64 Mi | 256 Mi | 8 Gi |
| registry-ui (joxit nginx, static page + `/v2` proxy; `kubectl top`, 2026-10-16) | 4 Mi | 16 Mi | 64 Mi | - |
| Homepage (`kubectl top`, 2026-10-16, ~10 min after start) | 102 Mi | 128 Mi | 512 Mi | - |
| blackbox-exporter | 15 Mi | 24 Mi | 64 Mi | - |
| Jenkins controller + config-reload (idle) | 625 Mi | 1056 Mi | 2176 Mi | 8 Gi |
| Backstage | 293 Mi | 512 Mi | 1024 Mi | - |
| Artifactory OSS (artifactory-0 2916, frontend 196, jfbus 431, PostgreSQL 159) | 3707 Mi | 4672 Mi | 9472 Mi | 10 + 4 Gi |
| demo-api x2 (the deployed sample app) | 152 Mi | 128 Mi | 512 Mi | - |
| **Total** | **9350 Mi (9.1 GiB)** | 11142 Mi | 17408 Mi (+ unlimited Argo CD) | 40 Gi |

**Day 0 (2026-12-11) delta**, `kubectl describe nodes` / `kubectl top` before the change
(raw output in the Day 0 notes, not in git): requests 12534 Mi memory / 6245 m CPU
across the three nodes (30 / 41 / 33 % of each node's memory), usage 5704 / 5230 / 4133 Mi.
Removing Artifactory (requests 4672 Mi / 2075 m, usage 4406 Mi), pausing Plane (11 pods:
1216 Mi / 225 m requested, 1333 Mi used) and pausing Backstage (512 Mi / 100 m requested,
198 Mi used) frees about **6.4 GiB of requests and ~5.8 GiB of real memory** (the rows above
for Artifactory and Backstage, and Plane, no longer apply); requests drop to about
6.1 GiB of 35 GiB. PVC use drops by 14 Gi once the Artifactory PVCs are deleted by hand.

Nodes at the same moment (`kubectl top nodes`, working set, includes page cache the
pod numbers leave out): rke2-s1 3408 Mi (28%), rke2-a1 3944 Mi (33%), rke2-a2 5351 Mi
(44%) = **12.7 GiB of 35.0 GiB (36%)**. CPU 32-45% of 4 vCPU per node when idle; a2
sat at 66% while everything restarted at once.

Artifactory per container (`kubectl top pod -n artifactory --containers`; limit in
brackets): artifactory (core JVM) 1083 Mi [3 Gi], access 892 [1 Gi], jfconfig 508 [768],
topology 355 [512], jfbus 377 [512], PostgreSQL 159 [768], frontend 144 [384], router x3
38-41 [256], event 10 [512], metadata 17 [768], observability x3 12 [128].

What the measurement changed:

- **The estimates were too small where it mattered.** jfconfig was OOMKilled (137) on its
  first start with a 512 Mi limit and then ran at 508 Mi; the limit is now 768 Mi.
  access (892 of 1024 Mi) and topology (355 of 512) are close; a JVM sizes its heap from
  its limit, so high use is not proof of a need, but if either is OOMKilled raise it.
- **The earlier estimate was 8.1 GiB of requests for the platform alone** (helm-template
  sums). Declared requests for everything running are 10.7 GiB, of which RKE2's own pods
  ask for 3.1 GiB, and actual use is 9.0 GiB.
- **Argo CD is 764 Mi measured, not the 704 Mi "controller, server, repo-server, redis"
  guessed earlier**: the manifest install also runs dex, notifications and the
  ApplicationSet controller (the Helm values that switched them off were never in use),
  and none of the seven pods has requests or limits, so the scheduler sees them as free.
- **Build-agent pod, measured 2026-10-16** (python + buildkit + deploy + jnlp; 960 Mi
  requested, 2816 Mi of limits; transient, so not in the totals above). `demo-api` `main`
  build #2, `kubectl top pod -n jenkins --containers` every ~10 s (metrics-server refreshes
  about every 15 s, so a short spike can be missed): peak **jnlp 323 Mi, buildkit 68 Mi,
  deploy 43 Mi, python 7 Mi** (about 440 Mi together). Build #3, `memory.peak` read from
  each container's cgroup every 2 s (counts page cache, so it is the safer upper bound):
  **jnlp 344 Mi [limit 512], buildkit 304 Mi [1536], python 93 Mi [512], deploy 36 Mi [256]**,
  about 780 Mi together. The limits have room; the requests (buildkit 512 Mi) are generous
  rather than tight. A build takes about 2 minutes on these VMs (the first pull of the four
  images is slower).

Fit: 9.0 GiB used / 11.0 GiB requested / 16.4 GiB of limits against 35.0 GiB. Nothing had
to be cut. Two honest caveats remain:

- **Disk is the tighter budget, not RAM.** 40 Gi of PVCs plus the images (Artifactory +
  Jenkins + Prometheus + Backstage are several GiB each); local-path does not balance
  anything: a volume lands on the node its pod is first scheduled to. (The VMs' disks
  were later raised to 60 GiB; disk use was not measured here.)
- **Memory is spread unevenly.** a2 holds 5.3 GiB, s1 3.4 GiB, because the scheduler
  places by request and Argo CD declares none.

## Start page and dashboards

| What | URL |
|---|---|
| Start page | http://192.168.0.23/ or http://home.192.168.0.23.nip.io (Homepage v2.4.0, released 2026-09-17; v2.5.0 of 2026-10-10 is under two weeks old) |
| Dashboards | Grafana, folder **Home lab**: [Home lab overview](http://grafana.192.168.0.23.nip.io/d/homelab-overview) and [Uptime](http://grafana.192.168.0.23.nip.io/d/homelab-uptime) |

**The start page** (`manifests/homepage/`, Application `74-homepage`, wave 7) is plain manifests from
Homepage's own Kubernetes docs: namespace, read-only ServiceAccount/ClusterRole (nodes, pods, namespaces,
ingresses, metrics.k8s.io), Deployment (non-root, 128 Mi request / 512 Mi limit), Service, Ingress. Tiles, in four groups:
Platform (Argo CD, Grafana, Backstage), CI (Jenkins, Artifactory, Registry), Playground (the kind playground's
Jenkins :30094, Gitea :30300, demo-api :30095) and Cluster (Kubernetes API, Prometheus). Each tile has the Wi-Fi URL as its link and a
`siteMonitor` status dot (green = answered with a status <= 403, so a login wall is "up"; red = no answer or >= 404), checked by
the Homepage pod against the in-cluster Service where there is one. Header widgets: Kubernetes cluster and per-node CPU/memory, a clock.
In-cluster tiles also show their pod's status and CPU/memory (`namespace` + `podSelector`).

- **Why the bare IP works, and why it does not swallow the tools:** the Ingress has a host-less rule next to the named
  host. ingress-nginx makes one nginx server block per named host and puts a host-less rule in the default server, which only
  receives requests whose `Host` matches no block, so `argocd.`, `grafana.`, `jenkins.`, `artifactory.`, `backstage.` and
  `registry.192.168.0.23.nip.io` still reach their apps (checked, below). An unknown host (`typo.192.168.0.23.nip.io`)
  reaches Homepage, which answers 400 because `HOMEPAGE_ALLOWED_HOSTS` (pod IP, `home.192.168.0.23.nip.io`,
  `192.168.0.23`, the Service name) does not list it. Homepage 2.x enforces that variable.
- **Widgets that need credentials** read `{{HOMEPAGE_VAR_*}}` from the Secret `homepage-widgets` (optional: Homepage starts
  without it). Create it from the Mac, values never in git (this copies the Grafana login from the existing Secret):

  ```bash
  GU=$(kubectl -n observability get secret grafana-admin -o jsonpath='{.data.admin-user}' | base64 -d)
  GP=$(kubectl -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d)
  kubectl create namespace homepage --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n homepage create secret generic homepage-widgets \
    --from-literal=HOMEPAGE_VAR_GRAFANA_USER="$GU" --from-literal=HOMEPAGE_VAR_GRAFANA_PASSWORD="$GP" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl -n homepage rollout restart deploy/homepage   # env is read at start
  ```
- **Widgets, honestly:** working: Kubernetes (cluster + nodes), Grafana (`version: 2`, admin login: dashboards,
  datasources, alerts). Not done: **Argo CD** (its widget needs an API token, i.e. a new local account `homepage` with the
  `apiKey` capability and a read-only role in `argocd-cm`/`argocd-rbac-cm`; creating an account and a token was left for
  the owner to approve, so Argo CD has a tile and a dot, not a widget); **Gitea** (token in the playground Gitea, which this
  work does not touch); **Jenkins** (Homepage 2.4.0 has no Jenkins widget).
- **No Homepage login** (`HOMEPAGE_AUTH_*` is off): anyone on the Wi-Fi sees the tiles, the Kubernetes numbers and the
  Grafana counters. Nothing on it can change anything.

**Add a tile:** add an entry to `manifests/homepage/config/services.yaml`, commit, push. The ConfigMap name carries a content hash
(kustomize), so the Deployment rolls by itself; Argo CD applies it in about a minute. Add the same URL as a Probe in
`manifests/monitoring/probes.yaml` to get history in Grafana.

**Why tiles and not iframes:** Grafana, Argo CD and Jenkins answer with `X-Frame-Options` / `Content-Security-Policy: frame-ancestors`
that forbid embedding on another origin, and the Wi-Fi names are different origins. Turning those headers off on three
logins would trade their clickjacking protection for a prettier page, so the page links out.

**Uptime** (`70-blackbox-exporter`, `72-monitoring`): the exporter probes every target every 30 s from inside the cluster,
twice where it can: `layer=in-cluster` (the Service URL: the app answers) and `layer=front-door` (the Wi-Fi name, out through
HAProxy and ingress-nginx and back: people can reach it). They fail separately. 21 targets, `probe_success{job="blackbox-http"}`,
one `Probe` object each in `manifests/monitoring/probes.yaml`; modules `http_up` (2xx, 3xx and 401/403 count as up) and
`http_up_insecure` (the Kubernetes API's own CA) in `values/blackbox-exporter.yaml`. The Argo CD ServiceMonitors
(`argocd-metrics`, `argocd-server-metrics`, `argocd-repo-server`) provide `argocd_app_info`.

**Dashboards as code:** `manifests/monitoring/dashboards/*.json`; a kustomize `configMapGenerator` makes ConfigMaps with the
label `grafana_dashboard: "1"` (what the sidecar watches, any namespace) and the annotation `grafana_folder: Home lab`. The folder
needs `sidecar.dashboards.folderAnnotation` and `provider.foldersFromFilesStructure` in `values/kube-prometheus-stack.yaml`
(without them every dashboard lands in "General"). Datasource: the provisioned Prometheus, uid `prometheus`.
Edit the JSON in git (or build it in Grafana, export, paste); the UI copy is read-only on purpose (`allowUiUpdates: false`).

- *Home lab overview:* app-up and front-door-up stat tiles (green/red), probe latency, Argo CD applications (count, health, sync, table), node CPU / memory /
  disk / network, pods per node.
- *Uptime:* `probe_success` state timeline, availability over the range, latency, HTTP status, TLS expiry (only the Kubernetes API is https).

Verified 2026-10-16 from the Mac over the Wi-Fi: `http://192.168.0.23/` and `http://home.192.168.0.23.nip.io/` -> 200 (Homepage);
`argocd.`, `grafana.`, `jenkins.`, `artifactory.`, `backstage.192.168.0.23.nip.io` -> 200 with their own pages (titles Argo CD, Grafana, Sign in - Jenkins,
JFrog, Platform Lab); `typo.192.168.0.23.nip.io` -> 400 from Homepage. A headless Chromium (Playwright image v1.63.0-noble, container removed after)
rendered all 11 tiles with a green status dot (HTTP 200 or 401, 81-874 ms), the Kubernetes widget (cluster + 3 nodes) and the Grafana widget (27 dashboards,
2 data sources). Prometheus: `probe_success{job="blackbox-http"}` 21 series, all 1; `argocd_app_info` 13 series. Every dashboard query returns data
against the live Prometheus. Not measured: how the pages look on a phone, or the Homepage page after the WSL restart.

**Gotcha found on the way:** Homepage v2.4.0 wants a `proxmox.yaml` in `/app/config` and, if it is missing, tries to copy a skeleton there on
restart; with single-file `subPath` mounts the directory is read-only, so the pod exited 1 (EACCES). `config/proxmox.yaml` (all comments) is in the
ConfigMap for that reason.

## Deploy

Prerequisites: the cluster is up and `kubectl` points at it; the VMs can reach
the internet (github.com, ghcr.io, docker.io, releases-docker.jfrog.io,
updates.jenkins.io, the chart repositories).

### 0. Let every node pull from the plain-http registry

Done by the cluster role, not by hand: `roles/rke2_cluster` writes
`/etc/rancher/rke2/registries.yaml` on every node from
`rke2_cluster_registry_mirrors` (default `10.77.0.31:30500`, http). On a running
cluster apply it with
`ansible-playbook -i homelab/generated/k8s.ini playbooks/rke2-registries.yml`
(one node at a time, agents first; see [`../README.md`](../README.md#3-vms-and-one-multi-node-rke2-cluster)).

Without it, builds succeed (BuildKit pushes with `registry.insecure=true`) and
the **deploy** stage fails with `ImagePullBackOff` / `http: server gave HTTP
response to HTTPS client`.

### 1. Argo CD (already installed)

One install, from the pinned official manifest, with its Ingress. The steps,
the tunnel and the way to read the initial admin password (straight to the
clipboard) are in [`../argocd/README.md`](../argocd/README.md).

### 2. Create the secrets (no secrets are in git)

Namespaces first, because the Secrets must exist before the charts start:

```bash
kubectl create ns jenkins; kubectl create ns observability
# (+ `kubectl create ns artifactory` and its 3 Secrets, below, until 2026-12-11; not needed any more)

kubectl -n jenkins create secret generic jenkins-admin \
  --from-literal=jenkins-admin-user=admin \
  --from-literal=jenkins-admin-password="$(openssl rand -base64 18)"

kubectl -n observability create secret generic grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$(openssl rand -base64 18)"

kubectl -n artifactory create secret generic artifactory-keys \
  --from-literal=master-key="$(openssl rand -hex 32)" \
  --from-literal=join-key="$(openssl rand -hex 32)"
ART_PW="$(openssl rand -base64 18)"
kubectl -n artifactory create secret generic artifactory-admin \
  --from-literal=password="$ART_PW" \
  --from-literal=bootstrap.creds="admin@*=$ART_PW"   # the pod reads THIS key (see values/artifactory.yaml)
kubectl -n artifactory create secret generic artifactory-postgresql \
  --from-literal=password="$(openssl rand -hex 16)" \
  --from-literal=postgres-password="$(openssl rand -hex 16)"
```

| Secret | Namespace | Keys | Read by |
|---|---|---|---|
| `jenkins-admin` | jenkins | `jenkins-admin-user`, `jenkins-admin-password` | Jenkins chart `controller.admin.existingSecret` |
| `grafana-admin` | observability | `admin-user`, `admin-password` | Grafana `admin.existingSecret` |
| `artifactory-keys` | artifactory | `master-key`, `join-key` | `masterKeySecretName` / `joinKeySecretName` |
| `artifactory-admin` | artifactory | `password`, `bootstrap.creds` | `artifactory.admin.secret` (+ `dataKey`) |
| `artifactory-postgresql` | artifactory | `password`, `postgres-password` | PostgreSQL subchart `auth.existingSecret`; the name is `<release>-postgresql`, which is where Artifactory reads the DB password |

**Or let a script do it with one password for every tool:** `HOMELAB_ADMIN_PASSWORD='...' homelab/platform/secrets.sh --apply`
(see [Run these yourself](../README.md#run-these-yourself)). It also sets `artifactory-admin`'s `bootstrap.creds` key
(`admin@*=<password>`), which is what `values/artifactory.yaml` reads (`dataKey: bootstrap.creds`); a Secret with only
`password` makes Artifactory's Access service die at bootstrap (see Verified, below).

Back these up somewhere outside the cluster if you care about the data: losing
`artifactory-keys` makes Artifactory's encrypted data unreadable. Read one back with e.g.
`kubectl -n jenkins get secret jenkins-admin -o jsonpath='{.data.jenkins-admin-password}' | base64 -d`.

**Why Argo does not fight them:** none of these Secrets is a rendered object
of any chart (each chart is told to use an existing Secret), so Argo never
sees them and there is nothing to diff or prune. Without that setting, the
Jenkins, Grafana and PostgreSQL charts would each generate a random password at
`helm template` time; Argo re-renders constantly, so the Secret would be
permanently OutOfSync and, worse, PostgreSQL's password would change under an
already-initialised database. The only `ignoreDifferences` in the directory is
in the optional self-managing Argo CD app (for `argocd-secret`, which the
server fills at runtime).

### 3. Hand over to git

```bash
kubectl apply -f homelab/platform/project.yaml -f homelab/platform/root.yaml
kubectl -n argocd get applications -w
```

The repository is public, so Argo CD reads it anonymously over HTTPS; no
repository credentials are configured. Argo reads `feat/playground` from
GitHub, so changes must be **pushed** to take effect.

Expect the first full sync to take 15-25 minutes (2026-10: most of it Artifactory, since removed) and
the Jenkins plugin download.

## Reaching it: from any device on the home Wi-Fi

Plain http, no certificate to trust, one login everywhere: user `admin`, the
password set by `secrets.sh` (`HOMELAB_ADMIN_PASSWORD`, never in git). The
user's decision (2026-10-16), knowing that logins then cross the Wi-Fi in
clear text and that anyone on it can reach every login page.

Verified 2026-10-16 from the Mac over the Wi-Fi, real nip.io DNS, real logins:

| Tool | URL | Page | Login check |
|---|---|---|---|
| Argo CD | http://argocd.192.168.0.23.nip.io | 200 | `POST /api/v1/session` 200; cookie without `Secure` |
| Grafana | http://grafana.192.168.0.23.nip.io | 200 | `/api/user` 200 |
| Jenkins | http://jenkins.192.168.0.23.nip.io | 200 | `/whoAmI` 200 (wrong password: 401) |
| ~~Artifactory~~ | removed 2026-12-11 (Harbor replaces it) | - | - |
| Backstage (**paused**, 503) | http://backstage.192.168.0.23.nip.io | 200 | guest (read-only) |
| Registry UI | http://registry.192.168.0.23.nip.io | 200 | admin / shared password (basic auth; no credentials: 401) |
| Headlamp (Kubernetes UI) | http://headlamp.192.168.0.23.nip.io | 200 | admin / shared password once, then a cookie (cluster-admin; see [Headlamp](#headlamp)) |
| Tracker (Plane, **paused**, 404) | http://tracker.192.168.0.23.nip.io | 200 | `admin@homelab.local` / shared password (`POST /auth/sign-in/` 302 to `/`, then `/api/users/me/` 200; wrong password 302 to `?error_code=5065`); API key: `/api/v1/users/me/` 200, none 401 |
| Homepage (start page) | http://192.168.0.23/ and http://home.192.168.0.23.nip.io | 200 | none (see [Start page and dashboards](#start-page-and-dashboards)) |
| Kubernetes API | https://192.168.0.23:6443 | — | `homelab/generated/rke2-lan.kubeconfig` (`homelab/mac/lan-kube-api.sh`) |

The Wi-Fi names are `manifests/lan-ingress/` (Argo CD app `lan-ingress`) and,
for Argo CD itself, `homelab/argocd/ingress.yaml`. The LAN IP is in those two
files only; the tools' browser-facing URLs (Grafana `root_url`, Backstage
`baseUrl`, Jenkins `jenkinsUrl`) follow the Wi-Fi names. Argo CD runs with
`server.insecure=true` (`homelab/argocd/argocd-cmd-params-cm.yaml`): without
it the login cookie is `Secure` and a plain-http browser loops on the login.

**Registry UI** (`manifests/registry/registry-ui.yaml`, joxit/docker-registry-ui 2.6.0)
is read-only: it lists `platform-lab/demo-api` and its tags through its own nginx,
which proxies only GET/HEAD on `/v2` to the registry Service (a push or delete
through the UI host is 403). The registry itself stays off the Ingress; Jenkins and
containerd keep using NodePort 30500. RKE2's ingress-nginx has snippet annotations
disabled, so the method restriction lives in the UI's nginx config, not the Ingress.
Its Ingress (`registry-ui-lan`, in `manifests/lan-ingress/`) uses ingress-nginx basic
auth from Secret `registry-ui-auth`, which is **not in git**. Create it once from the
Mac (the password is read from the environment, never typed into a command line):

```sh
export KUBECONFIG=$PWD/homelab/generated/rke2-lan.kubeconfig
printf 'admin:%s' "$(printf '%s' "$HOMELAB_ADMIN_PASSWORD" | htpasswd -niBC 10 '' | tr -d ':\n')" > "$TMPDIR/registry-ui.auth"
kubectl -n registry create secret generic registry-ui-auth --from-file=auth="$TMPDIR/registry-ui.auth"
rm -f "$TMPDIR/registry-ui.auth"
```

Without the Secret the Ingress answers 503 (it fails closed, not open). To change the
password, delete the Secret and run the commands again. Verified 2026-10-16 over the
Wi-Fi: no credentials 401, wrong password 401, admin 200; `/v2/_catalog` lists
`platform-lab/demo-api` with tags `main-488bac7e-1`, `-2`, `-3`; `POST`, `PUT`,
`PATCH` and `DELETE` on `/v2/platform-lab/x/blobs/uploads/` and a manifest `DELETE`
are 403; `HEAD` on a manifest 200; `http://10.77.0.31:30500/v2/_catalog` from WSL
still answers.

### Headlamp

Headlamp (`apps/46-headlamp.yaml`, `values/headlamp.yaml`) is the Kubernetes web
UI: workloads, logs, exec, events, YAML edit. It runs as its own ServiceAccount
(bound to `cluster-admin`), so it does not ask for a token. In front of it is a
cookie login (`manifests/headlamp/auth.yaml`): the first visit is redirected to
`/_auth/login`, which asks once for admin / the shared password and sets a 30-day
cookie; every request after that (WebSocket watches included) is checked for the
cookie by ingress-nginx `auth-url`. Plain basic auth on the Ingress was tried
first: the browser kept re-prompting, because it does not resend basic-auth
credentials on WebSockets and on the manifest/favicon requests.

Two Secrets in namespace `headlamp`, **not in git**. `headlamp-auth` is the
password (htpasswd, key `auth`); the quickest is a copy of the registry UI's
(nothing is decoded or printed). `headlamp-session` is the random cookie value;
replacing it (and restarting `deploy/headlamp-auth`) logs every browser out.

```sh
export KUBECONFIG=$PWD/homelab/generated/rke2-lan.kubeconfig
kubectl -n registry get secret registry-ui-auth -o jsonpath='{.data.auth}' \
  | python3 -c 'import sys,json; print(json.dumps({"apiVersion":"v1","kind":"Secret","metadata":{"name":"headlamp-auth","namespace":"headlamp"},"type":"Opaque","data":{"auth":sys.stdin.read().strip()}}))' \
  | kubectl apply -f -
kubectl -n headlamp create secret generic headlamp-session --from-literal=token="$(openssl rand -hex 32)"
```

Without them the login pod does not start and Headlamp answers 500: closed, never
open. Verified 2026-10-17 over the Wi-Fi: no cookie -> 302 to the login; login
without / with a wrong password 401; admin 200 + cookie; with the cookie `/`,
`/manifest.json`, `/favicon.ico` and the API 200, a WebSocket watch 101; a forged
cookie -> 302. The login is cluster-admin from any device on the Wi-Fi, the same
reach as Argo CD's admin; for a read-only UI set
`clusterRoleBinding.clusterRoleName: view` in `values/headlamp.yaml`.

### Paperclip

Paperclip (`apps/82-paperclip.yaml`, `manifests/paperclip/`, wave 8) is the pilot "virtual
team" for the Larchwood program: four AI agents (Mentor, DevOps Lead, PM, Developer) on the
`claude_local` adapter. Server and Postgres 17 are plain StatefulSets with their own PVCs
(no CloudNativePG in the cluster). `authenticated` + `private`, public URL
`http://paperclip.lab.internal` (also `paperclip.192.168.0.23.nip.io`, listed in
`PAPERCLIP_ALLOWED_HOSTNAMES`; a new LAN IP needs that value and the Ingress edited).
The image has the `claude` CLI installed (Dockerfile at the release tag), so no custom image.

Before the first sync: `homelab/platform/paperclip-setup.sh secrets` creates
`paperclip-secrets` (Postgres password and `BETTER_AUTH_SECRET` random; `ANTHROPIC_API_KEY`
read from `~/.config/larchwood/anthropic.key`). Nothing secret is in git.
Upgrade: bump the tag in `manifests/paperclip/paperclip.yaml` and `PAPERCLIP_VERSION`; the server
applies migrations at start (`PAPERCLIP_MIGRATION_AUTO_APPLY=true`).
**Upgrades need the image preloaded on the nodes first:** the image is about 5 GB compressed and
containerd on the RKE2 VMs gets "connection reset by peer" from ghcr.io after roughly 80 s on a big layer
(a plain `curl` of the same layer from the WSL host or the Mac succeeds), so the kubelet never finishes
the pull. Until pulls work through the home connection: on the WSL box `docker pull --platform
linux/amd64 ghcr.io/paperclipai/paperclip:<tag>`, `docker save` it to a tar, then on each of
`rke2-s1`, `rke2-a1`, `rke2-a2` `incus exec <node> -- /var/lib/rancher/rke2/bin/ctr --address
/run/k3s/containerd/containerd.sock -n k8s.io images import --platform linux/amd64 -` with the tar
on stdin; delete the tar afterwards. Only then bump the tag. Never delete the namespace
(StorageClass reclaim policy is Delete). The company, agents and budgets live in the database
(not in git); the login for the CEO is in `~/.config/larchwood/paperclip-admin.txt`.

Measured on 2026-12-12: server idle about 300m CPU and 530 MiB, up to roughly 1-2 cores and 1.0 GiB while an agent run is in flight, Postgres about 230 MiB; a Haiku chat reply costs well under a cent and takes about 35-120 s.

Helper agents (Mentor, On-call Lead, PM; created through the Paperclip API, not in git): the PM's routine
"Context refresh" runs `/opt/paperclip-tools/export-context.py` (a ConfigMap from `manifests/paperclip/context/`)
and writes the trainee-visible GitLab content (backlog issues, handbook, ai-kit docs, wikis, READMEs, `lab.md`)
to `/paperclip/shared/context` on the Paperclip volume, read-only by convention; the script refuses anything
under `larchwood-stays/ceo`. Read-only cluster access for the agents: ServiceAccount `agents-view` bound to the
built-in `view` ClusterRole (`manifests/paperclip/agents-view-rbac.yaml`); its token Secret is made by
`paperclip-setup.sh agents-token` and stored in Paperclip as a company secret. The image has no `kubectl`, so
the agents call the API with curl.

### Tracker (Plane)

Plane Community Edition (`apps/80-plane.yaml`, `values/plane.yaml`, wave 8) is the
Jira-like board the interview drills live on: one ticket per drill, moved by `play`
(`playground/tracker/README.md`: why Plane, what the candidate sees, the hook).
http://tracker.192.168.0.23.nip.io, login **`admin@homelab.local`** / the shared
password (Plane logs in by e-mail). Public sign-up is off.

What runs (namespace `plane`, chart plane-ce 1.8.4 of 2026-09-29, images v1.4.2 of
2026-08-23 from `artifacts.plane.so`): web, space, admin (god-mode), live, api,
worker, beat-worker, PostgreSQL 15.7 (2 Gi), Valkey, RabbitMQ, MinIO (1 Gi), plus
two Jobs (migrations, bucket). Measured 2026-10-17, idle: **~1.2 GiB** (worker 373 Mi,
api 149, beat 146, live 142, RabbitMQ 138, space 97, MinIO 76, PostgreSQL 39,
admin/web/Valkey under 10 each); requests 1.3 GiB. The chart gives the four
datastores and the Jobs no resources, so `manifests/plane/limitrange.yaml` does
(64 Mi / 25m requested, 768 Mi limit). The first start runs ~150 migrations: **21
minutes** on these VMs, the api waiting on them (`Waiting for database migrations`);
a restart later takes seconds.

Three Argo CD traps in this chart, handled in `apps/80-plane.yaml` (comments there):
every pod template has `timestamp: {{ now }}` (ignored + `RespectIgnoreDifferences`,
otherwise selfHeal rolls all Plane pods on every reconcile); `volumeClaimTemplates`
rendered with fields the API server drops (ignored, as for Artifactory); Jobs named
`plane-api-migrate-1` with an immutable template (**to upgrade: bump `planeVersion`,
then delete both Jobs** so Argo re-creates them).

Plain http needs no setting: the chart puts `http://tracker...` in
`CORS_ALLOWED_ORIGINS`, and Plane then issues its session and CSRF cookies without
`Secure`.

**Not in git, from the Mac** (`homelab/platform/plane-setup.sh`, which prints no value):

```sh
homelab/platform/plane-setup.sh secrets                               # once, before the first sync
HOMELAB_ADMIN_PASSWORD='...' homelab/platform/plane-setup.sh admin    # after the api is up; re-run to change it
homelab/platform/plane-setup.sh token     # API key -> ~/.config/platform-lab/tracker.env (= playground/tracker/token.sh;
                                          # sync.sh runs it by itself; one reused token, label "platform-lab sync")
homelab/platform/plane-setup.sh check
```

| Secret (ns `plane`) | Keys | Read by |
|---|---|---|
| `plane-pgdb` | `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` | PostgreSQL |
| `plane-rabbitmq` | `RABBITMQ_DEFAULT_USER`, `RABBITMQ_DEFAULT_PASS` | RabbitMQ |
| `plane-app-env` | `SECRET_KEY`, `LIVE_SERVER_SECRET_KEY`, `REDIS_URL`, `DATABASE_URL`, `AMQP_URL` | api, worker, beat, migrator |
| `plane-live-env` | `LIVE_SERVER_SECRET_KEY`, `REDIS_URL` | live |
| `plane-doc-store` | `USE_MINIO`, `MINIO_ROOT_*`, `AWS_*`, `FILE_SIZE_LIMIT` | MinIO, api, workers |

`secrets` generates random values only for Secrets that are absent (re-using the
existing ones so `DATABASE_URL` keeps the password PostgreSQL was initialised with)
and never rotates; `SECRET_KEY` encrypts Plane's instance settings, so do not change
it on a running instance. `admin` runs Django's shell in the api pod with the password
on stdin (Plane's own sign-up form refuses short passwords): it creates the user, the
instance-admin role, marks setup done, turns sign-up off, creates the workspace
`interview-prep` and skips onboarding, then signs in over the front door and prints
only HTTP codes. Without the Secrets the pods wait in `CreateContainerConfigError`.
Start page tile "Tracker" (group Playground); Probes `plane-in-cluster`
(`/api/instances/` on the api Service) and `plane-front-door`.

Prometheus and Alertmanager have **no Ingress** (neither authenticates):
`kubectl -n observability port-forward svc/kube-prometheus-stack-prometheus 9090`
(Alertmanager: `svc/kube-prometheus-stack-alertmanager 9093`). Grafana, which has a login, is the UI.

The old tunnel names (`ssh -N -L 8443:10.77.0.31:443 homelab-1-wsl`, then
`https://<tool>.127.0.0.1.nip.io:8443`) still route, but redirects and links now
point at the Wi-Fi names.

## Verified (2026-10-16)

On the live cluster, from the Mac, against `https://192.168.0.23/` (HAProxy -> ingress-nginx
hostPorts) with the tool's `Host` header, no credentials:

| Tool | Request | Status |
|---|---|---|
| Argo CD | `GET /` Host `argocd.127.0.0.1.nip.io` | 200 |
| Grafana | `GET /login` | 200 |
| Jenkins | `GET /login` | 200 |
| Artifactory | `GET /` / `GET /artifactory/api/system/ping` | 200 / 200 |
| Artifactory | `GET /artifactory/api/repositories` (no credentials) | 401 |
| Backstage | `GET /` / `GET /.backstage/health/v1/liveness` | 200 / 200 |
| Prometheus | `GET /` Host `prometheus.127.0.0.1.nip.io` | 404 (Ingress removed on purpose) |
| any | plain `http://` on :80 | 308 to https |

- **Argo CD:** `kubectl -n argocd get app` -> 9 of 9 `Synced` + `Healthy`, after the
  Application health check was applied (the root app showed `Degraded` while Artifactory was).
- **Prometheus:** `up{job="node-exporter"}` -> 3 series (10.77.0.31/.32/.33:9100), all 1; no
  target is `up==0` (apiserver, kubelet x9, coredns x2, KSM, Grafana, Alertmanager x2, ...).
- **Backstage:** with a guest token, `GET /api/catalog/entities` -> **22 entities** (7
  Component, 4 System, 3 Group, 3 Resource, 2 Location, 1 each API, Domain, Template), so the
  catalog URL in `values/backstage.yaml` was fetched from GitHub and parsed.
- **Memory:** the table under Sizing.

CI path, run 2026-10-16 from the Mac (Jenkins REST with crumb, `kubectl` on the LAN kubeconfig):

| Test | Evidence |
|---|---|
| **Jenkins `demo-api` `main` build** (Kubernetes agent, shared library, BuildKit push, deploy) | Build #2 (triggered with `POST /job/demo-api/job/main/build`): SUCCESS in about 2 min; stages Declarative: Checkout SCM, Test, Build image, Deploy, Declarative: Post Actions. Console: `pushed 10.77.0.31:30500/platform-lab/demo-api:main-488bac7e-2`, `kubectl -n demo-ci rollout status deployment/demo-api` ended `successfully rolled out`. Both `demo-api` pods Running with that image (rke2-a2 and rke2-s1, so containerd pulled it over plain http from the NodePort registry through the `registries.yaml` mirror). `port-forward` + GET `/` -> `{"app":"demo-api","version":"main-488bac7e-2"}`. Build #3 (re-run for the cgroup peaks) also SUCCESS. Agent memory: Sizing. |
| **Jenkins -> Artifactory** | Credential `artifactory-admin` (username/password, created with `POST /credentials/store/system/domain/_/createCredentials`) and job `artifactory-publish-test` (REST `createItem`; script in [`fixtures/artifactory-publish-test.Jenkinsfile`](fixtures/artifactory-publish-test.Jenkinsfile); runs on the library's `podtemplates/build.yaml`, container `deploy`). Build #1 SUCCESS: `upload HTTP 201`, `download HTTP 200`, `sha256 MATCH` (27d86279...1a46) against `http://artifactory.artifactory.svc.cluster.local:8082/artifactory/generic-local/jenkins/1.txt` (Service `artifactory`, ports 8082/8081); the password shows as `****` in the console; Artifactory's own `api/storage` reports the same sha256. The job and credential are **test fixtures and stay on the instance** (Jenkins keeps them on its PVC; they are not in JCasC). |
| **Artifactory OSS repo types** (UI endpoint `POST /ui/api/v1/ui/auth/login`, which needs `X-Requested-With: XMLHttpRequest` and an `Origin` header or it answers 403, then `POST /ui/api/v1/ui/admin/repositories` with `remoteRepoConfig`) | **Maven remote works**: `maven-remote` -> `https://repo1.maven.org/maven2`; GET `/artifactory/maven-remote/junit/junit/4.13.2/junit-4.13.2.pom` -> 200, 27018 bytes, cached in `maven-remote-cache` (sha256 569b6977...d94). **PyPI remote is created (200) but unusable**: `/artifactory/api/pypi/pypi-remote/simple/requests/` -> 404 (also without the trailing slash and `/simple/`), and `pip download requests==2.32.3 --no-deps -i http://admin:***@artifactory.192.168.0.23.nip.io/artifactory/api/pypi/pypi-remote/simple` -> "Could not find a version ... (from versions: none)"; the pod reaches pypi.org (200), so it is the OSS build not serving the PyPI API. npm, Docker (local and remote) entries were also accepted at creation (200); Docker `/v2` and npm `/api/npm` routes answered 404 / 401 and nothing was pushed. Repo delete is Pro-only. |
- **Artifactory's root cause** (two parts; both fixed in git):
  1. `artifactory.admin.dataKey: password` made the chart mount the bare password as Access'
     `bootstrap.creds`, which must be `admin@*=<password>`. Access died at bootstrap
     ("Illegal credentials file - each line is expected to be in the format: user=pass"),
     never wrote the join key, and every other container waited on it (router: "Join key is
     missing") until the startup probes killed it. Fixed by a `bootstrap.creds` key in the
     Secret and `dataKey: bootstrap.creds`.
  2. jfconfig was OOMKilled at 512 Mi (limit now 768 Mi).
  After the fix `artifactory-0` reached 8/8 about 13 minutes after the pod started. Expect
  that on every pod start: the core container starts before Access has written the join key,
  fails once ("Failed resolving join key"), and is restarted by its startup probe, so a start
  shows 4-6 restarts and takes 10-15 minutes on three busy VMs. That is the chart's
  start-up ordering, not a fault.
- **After a WSL restart** (the Windows Update of WSL stopped the lab): nothing was broken
  persistently. The VMs cold-booted (about 3 minutes), all pods restarted at once, and
  `https://192.168.0.23/` timed out or returned 503 until each node's ingress-nginx and the
  app behind it were Ready. HAProxy log: started 21:57:22, all 3 backends DOWN, rke2-s1 UP
  21:58:09, rke2-a2 22:00:35, rke2-a1 22:00:51. The CNI hostPort rules
  (`CNI-HOSTPORT-DNAT` for :80/:443) were present on all three nodes, `iptables` is installed,
  and there were no sandbox/portmap events, so the earlier leaked-IP failure did not recur.
  Budget about 4 minutes after the VMs start for the front door and 10-15 for Artifactory.
  HAProxy's check is layer 4 (it cannot see "backend app not Ready"), so during that window
  it forwards to nodes whose ingress answers 503.

### Backstage in a browser (2026-10-16)

Driven like a person, in headless Chromium 1.57 (Playwright image `v1.57.0-noble`, package
pinned the same) from the Mac over the home Wi-Fi, plain `http://backstage.192.168.0.23.nip.io`.
Re-runnable: [`tests/backstage-smoke.sh`](tests/backstage-smoke.sh) (needs Docker; writes
screenshots and `results.json` to `tests/out/`, which is git-ignored). Screenshots are **not
stored in git**: they stay in `tests/out/` on the machine that ran it.

Worked (all on the final run, 0 failed steps):
- Root `/` -> HTTP 200, title "Platform Lab"; guest "Enter" signs in and lands on the catalog.
  The page really is a non-secure context (`isSecureContext=false`, no `crypto.randomUUID`).
- **The catalog is served at `/`, not `/catalog`**: `/catalog` is the 404 page ("Looks like
  someone dropped the mic!"), because `page:catalog` is moved to `path: /` in the values.
- Catalog table: 7 Component rows (argocd, artifactory, backstage, demo-api, flux, jenkins,
  platform-lib), exactly the 7 in `catalog/components.yaml`. The API from the browser session
  gives **22 entities**: 7 Component, 4 System, 3 Group, 3 Resource, 2 Location, 1 each API,
  Domain, Template = the 20 documents in `catalog-info.yaml` + `catalog/*.yaml` (1 Location, 7
  Component, 1 API, 3 Group, 3 Resource, 1 Domain, 4 System) plus the Template that
  `templates/new-service/template.yaml` adds and the Location Backstage generates for the
  configured `catalog.locations` URL. Nothing missing, nothing extra.
- demo-api entity page: overview renders, Owner app-team, System demo-product, lifecycle
  experimental, the two links from the annotations. APIs tab lists the `demo-api` API
  (OpenAPI, app-team); its Definition tab renders swagger-ui with `GET /` and `GET /healthz`.
- Catalog Graph (`/catalog-graph`, root demo-api): 20 nodes and the relations drawn
  (ownerOf, partOf, providesApi, dependsOn); the sidebar's Visualizer renders too.
- Kubernetes tab, demo-api: cluster `rke2`, **2 pods, no pods with errors**, the `demo-api`
  Deployment and NodePort Service in `demo-ci`. The `backstage` component's tab (label selector)
  shows its own pod. The permission-framework workaround holds: no "Permission required".
- API Explorer, Create (the Template is listed), Docs (empty: no TechDocs annotations), Settings
  (profile `user:development/guest`) all render.

Switched off on purpose (404 page, as designed): `/search`, `/notifications`.

Broken or odd, with the cause:
- **Kubernetes tab warning banner (real defect, fixed):** "There was a problem retrieving
  Kubernetes objects ... `/apis/argoproj.io/v1alpha1/namespaces/demo-ci/rollouts` NOT_FOUND 404".
  The Argo Rollouts `customResources` entry came from the EKS values and RKE2 has no such CRD.
  The pods were listed anyway. Entry removed (commit b17fb2f); banner gone afterwards.
- **Backstage was killed by its own startup probe (real defect, fixed):** after the pod rolled
  for that change it restarted 4 times in 4 minutes (`Startup probe failed ... connection
  refused`, exit 0). The chart allows 3 x 10s with a 1s timeout; a cold start here takes 35-60s.
  Startup probe now 30 x 10s, 3s timeouts (commit 31031f2); the new pod started with 0 restarts.
- **`globalThis.crypto.randomUUID is not a function`**, an uncaught error in the browser console
  on every page that loads the entity/API/scaffolder/docs plugins (stack: `subscribe` in
  `module-backstage`, called from the signals/observable client). It is the plain-http
  secure-context problem named in `values/backstage.yaml`; `api:signals` cannot be switched off
  (it broke catalog, api-docs and scaffolder). **No visible effect** on any page tested, so it is
  left alone; it will go away with https, not before.
- `GET /api/catalog/entities/by-name/user/development/guest` -> 404 on Settings: the guest user
  has no User entity in the catalog. Harmless (the "Owned" filters show 0).
- No Dependencies tab and no CI/CD tab on entity pages: the image's entity page has only
  Overview / TechDocs / APIs / Kubernetes, and no Jenkins plugin, so the `jenkins.io/job-full-name`
  annotation does nothing. Not an http problem; relations are visible in the Catalog Graph.

## Not verified yet

Done earlier (static only): the YAML parses and passes `yamllint`; `helm template`
succeeds for every chart at its pin; every `$values/...` path and `path:` in `apps/` resolves.

Not done:
- Artifactory OSS **Docker and npm** repositories were only *created* through the UI endpoint
  (accepted); nothing was pushed or pulled. PyPI was tried and does not work (see Verified).
  OSS cannot delete repositories (`DELETE /artifactory/api/repositories/<key>` and the UI delete
  route both answer "available only in Artifactory Pro"), so the probe repos `pypi-remote`,
  `npm-remote`, `docker-remote` and `docker-probe` are still there as inert config entries.
- **Backstage over https** was not tried (the front door is http by decision). Over http it was
  exercised in a browser (see Verified); the shared-library link and TechDocs content were not.
- The pipeline only deploys on branch `main`; a failing build's auto-rollback was not
  exercised in this pass.
- RKE2's `kube-controller-manager`, scheduler, etcd and kube-proxy scrapes are switched off
  in kube-prometheus-stack (they bind to localhost on RKE2).
- The 8443 SSH-tunnel path was not re-tested in this pass (the LAN path was).
- Pod pulls need working internet from the VMs; none of the images are mirrored.
