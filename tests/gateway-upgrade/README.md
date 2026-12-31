# gateway-upgrade

The Gateway API CRDs and Traefik, upgraded in kind from what the cluster runs to what the branch pins, then rolled
back, with the Gateway and routes of `infrastructure/gateway` serving at every step.

Nothing is restated: the CRDs are the kustomization `infrastructure-crds` applies (`spec.path` of
`clusters/bretagne/infrastructure-crds.yaml`, at the tag of `infrastructure/sources/gateway-api.yaml`, server-side);
Traefik is the chart of `infrastructure/gateway/release.yaml`, at its version, with its `values` verbatim and its
CRDs skipped (`crds: Skip`); the Gateway and the redirect are `kubectl kustomize infrastructure/gateway`, the
HelmRelease aside; the PriorityClass is `infrastructure/configs/priorityclasses`. The starting point is `from.env`:
**move it to the new versions once they are live.**

| Phase | CRDs | Traefik chart | Why |
|---|---|---|---|
| from | `from.env` | `from.env` | What runs. |
| new Traefik on old CRDs | `from.env` | branch | One merge can do this: `infrastructure-gateway` depends on `infrastructure-crds` being Ready, not on it having applied the new tag (they read different sources). |
| to | branch | branch | What the branch pins, Traefik restarted on it, and no `error` in Traefik's log. |
| rollback of the chart | branch | `from.env` | The first rollback step: the old Traefik on the new CRDs. |
| rollback of the CRDs | `from.env` | `from.env` | The old CRDs alone are **refused** by the new `safe-upgrades` ValidatingAdmissionPolicy; deleting the policy and its binding, then applying, works. |

At each phase: the Gateway `Programmed`; the test's HTTPRoute on `https-cv` `Accepted` and serving through its
`ResponseHeaderModifier`; a route from another namespace on `https-obsidian` refused (`allowedRoutes`); the
HTTP-to-HTTPS redirect `Accepted` and answering `301`; a listener with no route answering `404`. Requests go through
the NodePort, kube-proxy and the pod, as the edge does (minus the node's externalIP). The certificates are
self-signed stand-ins for cert-manager's.

## Rollback

1. Revert the chart version in `infrastructure/gateway/release.yaml`: Traefik 3.7 runs on the v1.7 CRDs (the same
   served and stored versions).
2. Only if the CRDs must go back too: first
   `kubectl delete validatingadmissionpolicybinding,validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io`,
   then revert the tag in `infrastructure/sources/gateway-api.yaml`. Without the first step `infrastructure-crds`
   fails on the CRDs, and every layer after it stops reconciling.

## By hand

Docker, kubectl, curl, jq, openssl and git on `PATH`; kind, helm and yq are fetched at pinned versions:

```bash
bash tests/gateway-upgrade/ci.sh
```
