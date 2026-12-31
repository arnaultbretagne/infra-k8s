# observability-upgrade

The prometheus-operator CRDs and the observability stack (kube-prometheus-stack, blackbox-exporter, Alloy, Loki)
upgraded in kind, on the cluster's Kubernetes (v1.36.4), from what the cluster runs to what the branch pins, then
rolled back in the staged order below, with `live-check.sh` at every phase. Then a partial CRD update, both ways,
detected and recovered. `tests/observability-webhook-recovery` covers the admission Secret lost during the upgrade.

Nothing is restated: chart versions, repositories and `values` are read from the HelmReleases and HelmRepositories;
the monitoring objects are `kubectl kustomize observability` (the PrometheusRules applied through the operator's
webhook, the Probes server-side dry-run only, so CI does not probe the public vhosts) and `live-monitors.yaml`, the
live objects this repository does not render (Cilium's ServiceMonitors, CNPG's PodMonitors), exported from the
cluster. The starting point is `from.env` and `from-kps-values.yaml`: **move them to what runs once the upgrade is
live.** The SOPS Secrets the values name (`grafana-admin`, `grafana-oidc`, `alertmanager-config`) get stand-in
values, the `local-path` StorageClass is kind's provisioner under that name. Helm runs as helm-controller does: hooks,
`--wait`.

| Phase | CRDs | Stack | Checked |
|---|---|---|---|
| from | `from.env` | `from.env` | Admission Secret `Opaque ca,cert,key`; the monitoring objects applied; the webhook; the targets snapshot. Control: main's node-exporter values on the new chart pass flags twice, the branch's do not. |
| CRDs first | branch | `from.env` | What `infrastructure-controllers` applies before `observability`. Every CRD Established with the exact schemas of the chart; the CEL and enum rules of the new CRDs refuse what they should (and a valid object is admitted); every monitoring object server-side; `verify`. |
| to | branch | branch | The admission Secret migrated to `kubernetes.io/tls` with the same CA and the legacy entries kept; the operator reading `tls.crt`; `verify`. |
| rollback 1/2 | branch | `from.env` | The old operator reading `/cert/cert` from the migrated Secret; `verify`; `newer-fields` (with a control that it catches a 0.95 field). |
| rollback 2/2 | `from.env` | `from.env` | The CRDs' schemas exactly the old chart's again; every monitoring object server-side; `verify`. |
| partial, forward | 3 CRDs `from.env`, 7 branch | `from.env` | `crds` reports it; Helm upgrading again (Flux's next attempt) recovers it. |
| partial, back | 3 CRDs branch, 7 `from.env` | `from.env` | `crds` reports it; `replace-crds.sh` recovers it, and Helm manages them after. |

`verify` is `live-check.sh verify`: the CRDs, the admission Secret and webhook, every pod Ready, no container
terminated in the last hour, the operator's image, node-exporter's flags and log, Alertmanager's loaded
configuration, Grafana's health, Loki receiving the namespace's logs from Alloy, blackbox-exporter's health, and
Prometheus' active targets against the snapshot taken before the upgrade.

## live-check.sh

The rollout and rollback checks, read-only (apart from server-side dry-runs), on kind as on the cluster with an admin
kubeconfig. A command that fails — no credentials, an API error, a Service that does not answer — is a `✖`, never a
pass. The targets are compared per scrape pool with the snapshot: a target that disappears has no `up` series, so
`up == 0` cannot see it, the count per pool does.

```bash
cd tests/observability-upgrade
./live-check.sh snapshot /tmp/targets-before.json        # before the merge
./live-check.sh verify /tmp/targets-before.json 0.96.0   # after it: CRDs and operator at 0.96.0
./live-check.sh crds 0.96.0                              # one check alone; also secret, webhook,
./live-check.sh newer-fields 32.0.1                      # targets FILE
```

## Rollout

On merge, `infrastructure-controllers` (`wait: true`) applies CRDs 34.0.0, then down the `dependsOn` chain
`observability` upgrades the stack: operator v0.96 never runs on older CRDs. The admission Secret is migrated by the
pre-upgrade hook (`Opaque` to `kubernetes.io/tls`, same certificates, legacy entries kept). Before merging, take the
snapshot; after, `kubectl get helmreleases -A` all Ready on the new versions, then
`./live-check.sh verify /tmp/targets-before.json 0.96.0` all `✔`.

## Rollback

**Staged, in two pull requests, never one revert.** A revert of the whole change downgrades the CRDs first
(`infrastructure-controllers` comes earlier in the chain) while operator v0.96 runs, and nothing bounds how long it
does if a layer in between stalls or the stack's downgrade fails.

1. **The stack, CRDs kept.** Put back `observability/{kube-prometheus-stack,blackbox-exporter,alloy,loki}.yaml` as
   they were (`git checkout <merge>^1 -- <those files>`), not the CRDs. The old operator runs on the new CRDs (they
   only add fields). First, `./live-check.sh secret`: if it reports **no legacy ca, cert, key**, the Secret was
   created afresh (see below) and the 92.1.0 operator cannot start on it; then, around the merge:
   `flux suspend helmrelease kube-prometheus-stack -n observability`, merge,
   `kubectl -n observability delete secret kps-admission`,
   `flux resume helmrelease kube-prometheus-stack -n observability`, and if the operator pod is in
   `CrashLoopBackOff`, `kubectl -n observability delete pod -l app=kube-prometheus-stack-operator`.
   Done when `kubectl get helmreleases -n observability` is Ready and
   `./live-check.sh verify /tmp/targets-before.json 0.94.1 0.96.0` is all `✔`.
2. **The gate.** `./live-check.sh newer-fields 32.0.1` must be `✔`: no live object holds a field the old CRDs would
   prune. If it lists some, remove them at their source first.
3. **The CRDs.** Put back `infrastructure/controllers/prometheus-operator-crds/release.yaml`. Helm patches the CRDs
   back (they are chart templates, no `resource-policy: keep`, the HelmRelease sets no `crds: Skip`): same served and
   storage versions, no CR touched. Done when `./live-check.sh crds 0.94.1` and
   `./live-check.sh verify /tmp/targets-before.json 0.94.1` are all `✔`.

**A partial CRD update** (a CRD apply that failed halfway: some CRDs at one version, some at another).
`./live-check.sh crds VERSION` lists each CRD not at VERSION, and `kubectl -n flux-system get helmrelease
prometheus-operator-crds` shows the failed upgrade; `observability` does not move meanwhile (`dependsOn`). Going
forward, Flux's next attempt recovers it, or `flux reconcile helmrelease prometheus-operator-crds -n flux-system
--force`. In any direction, `./replace-crds.sh VERSION` puts every CRD back exactly as that chart version ships it
(whole objects, Helm's ownership kept, CRs untouched), then `flux reconcile ... --force`.

**The admission Secret lost** (the hook deleted it and did not recreate it). It shows as: `./live-check.sh secret`
`NotFound`; the hook's Job failed (`kubectl -n observability get jobs`, the `kps-admission-create` log) and the
HelmRelease's upgrade with it; an operator pod that restarts stays in `ContainerCreating` with `FailedMount` events.
The running operator keeps serving the webhook with the certificate it loaded. With `failurePolicy: Ignore`, a
webhook the API server cannot reach or trust admits rules unvalidated: `./live-check.sh webhook` (an invalid rule
must be denied) is the check that sees it. Recovery: `flux reconcile helmrelease kube-prometheus-stack -n
observability --force` runs the hooks again: a new CA in a new Secret, the webhooks patched to it, the operator pod
starts. That Secret is created afresh, `kubernetes.io/tls` with `ca.crt, tls.crt, tls.key` only: `live-check.sh
secret` then reports the missing legacy entries, and step 1 above applies to any rollback.
`tests/observability-webhook-recovery` rehearses all of it.

## By hand

Docker, kubectl, node, curl, jq, openssl and git on `PATH`; kind, helm and yq are fetched at pinned versions:

```bash
bash tests/observability-upgrade/ci.sh
bash tests/observability-webhook-recovery/ci.sh
```

Refresh `live-monitors.yaml` (admin kubeconfig):

```bash
kubectl get servicemonitors -n kube-system -o json | jq -c '.items[] | select(.metadata.annotations["meta.helm.sh/release-name"] == "cilium")'
kubectl get podmonitors -A -o json | jq -c '.items[] | select(.metadata.ownerReferences[0].kind == "Cluster")'
# each object: {apiVersion, kind, metadata: {name, namespace, labels}, spec}, as YAML
```
