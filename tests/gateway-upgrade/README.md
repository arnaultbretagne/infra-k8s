# gateway-upgrade

The Gateway API CRDs and Traefik, moved in kind by the cluster's own Flux, from what the cluster runs to what the
branch pins and back, with the Gateway and routes of `infrastructure/gateway` serving at every step.

Nothing is restated, only versions change:
- **Flux** is `clusters/bretagne/flux-system` (v2.10.2 and its patches), without its sync.
- **The CRDs** come from the `gateway-api` GitRepository of `infrastructure/sources/gateway-api.yaml` (its tag set
  per phase), applied by the `infrastructure-crds` Kustomization of `clusters/bretagne/infrastructure-crds.yaml`
  (its dependency on `infrastructure-sources` aside).
- **Traefik** is the HelmRelease of `infrastructure/gateway/release.yaml` (its version set per phase: values,
  `crds: Skip`, remediation), from the HelmRepository of `infrastructure/sources/traefik.yaml`, installed by
  helm-controller.
- **The Gateway and the redirect** are `kubectl kustomize infrastructure/gateway`, the HelmRelease aside; the
  PriorityClass is `infrastructure/configs/priorityclasses`.

The starting point is `from.env`: **move it to the new versions once they are live.**

## Scenarios and phases

Two scenarios, each on a fresh kind cluster (Kubernetes v1.36.4):
- **upgrade**: `from.env` → the branch.
- **rollback**: the branch → `from.env`, the pull request that would take the change back once `from.env` has caught
  up. Skipped when the two are equal.

Each scenario runs five phases (CRDs, chart):

| Phase | CRDs | Chart | Why |
|---|---|---|---|
| from | from | from | The starting point. |
| chart first | from | to | One merge can do this: `infrastructure-gateway` depends on `infrastructure-crds` being Ready, not on it having applied the new tag (they read different sources). |
| to | to | to | Then Traefik restarted on it, as after any reschedule. |
| back: the chart | to | from | The first rollback step. |
| back: the CRDs | from | from | The second, then Traefik restarted. |

When a CRD move goes to a bundle older than the floor of the active `safe-upgrades` ValidatingAdmissionPolicy (read
from the policy itself: v1.5.0 for v1.6.x, v1.7.0 for v1.7.x), the test asserts that `infrastructure-crds` refuses
it, then runs the procedure below. Any other move must apply without help: an upgrade, or a rollback within the
policy's floor.

**At the end of each phase** (sampled once it has converged):
- the HelmRelease Ready with the version deployed, and no install or upgrade failures;
- `infrastructure-crds` Ready at the tag, the CRDs and the policy and binding at that bundle;
- the Gateway `Programmed`;
- the test's HTTPRoute on `https-cv` `Accepted`, serving `200` through its `ResponseHeaderModifier`;
- a route from another namespace on `https-obsidian` refused (`allowedRoutes`);
- the HTTP-to-HTTPS redirect `Accepted`, answering `301`;
- a listener with no route answering `404`;
- Traefik never restarted, and no `ERR`/`FTL`/`PNC` line in its log.

The log check reads Traefik's log in the format the values give it: `common`, as `log.format` is unset, and coloured,
as `log.noColor` is unset, so the ANSI sequences are dropped first (`json` is also understood). It fails when the log cannot be read or holds no line in that format. It first proves it detects
an error in that very format, on one of the log's own lines with its level rewritten to `ERR`.

**During each transition**, a request goes through the edge every 200 ms. The test reports how many were not `200`,
and the longest outage. It reports them, it does not assert them.

Requests go through the NodePort, kube-proxy and the pod, as the edge does (minus the node's externalIP). The
certificates are self-signed stand-ins for cert-manager's.

## Rollback

1. Revert the chart version in `infrastructure/gateway/release.yaml`. Traefik 3.7 runs on the v1.7 CRDs (the same
   served and stored versions).
2. Only if the CRDs must go back too, and their tag is older than the policy's floor, in this order:
   1. Merge the revert of the tag in `infrastructure/sources/gateway-api.yaml`. `infrastructure-crds` then fails on
      the CRDs, and the layers after it wait.
   2. Wait for the source to hold the old tag, and the Kustomization to have attempted it:
      ```bash
      kubectl -n flux-system get gitrepository gateway-api -o jsonpath='{.status.artifact.revision}'               # v1.6.3@sha1:…
      kubectl -n flux-system get kustomization infrastructure-crds -o jsonpath='{.status.lastAttemptedRevision}'   # v1.6.3@sha1:…
      ```
   3. Only then delete the policy and its binding. Nothing can re-create the newer policy now, since the only
      source for it holds the old tag.
      ```bash
      kubectl delete validatingadmissionpolicybinding,validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io
      ```
   4. Run `flux reconcile kustomization infrastructure-crds`, then check that it is Ready at the old tag, that the
      CRDs carry the old `gateway.networking.k8s.io/bundle-version`, and that the policy and binding are back at the
      old bundle.

   Deleting the policy before the source has moved does not work: any reconcile in between (hourly, or triggered)
   applies the newer policy again.

## By hand

Docker, kubectl, curl, jq, openssl and git on `PATH`; kind and yq are fetched at pinned versions. The run creates
its own kubeconfig in a temporary directory, and names the kind context on every command. It never reads or writes
`~/.kube/config`, whatever context is current there.

```bash
bash tests/gateway-upgrade/ci.sh
```
