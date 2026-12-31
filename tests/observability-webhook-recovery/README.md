# observability-webhook-recovery

The kube-prometheus-stack admission Secret lost during the upgrade, in kind (Kubernetes v1.36.4), and the recovery of
`tests/observability-upgrade/README.md` (Rollback) rehearsed. It shares that test's `lib.sh`, `from.env`,
`from-kps-values.yaml` and `live-check.sh`.

1. **from**: CRDs and kube-prometheus-stack of `from.env`; the Secret `Opaque ca,cert,key`; the webhook; a targets
   snapshot. Then the branch's CRDs.
2. **lost**: the Secret deleted, as a pre-upgrade hook that deleted it and failed to recreate it would leave it.
   `live-check.sh secret` reports it; the running operator still serves the webhook; a restarted operator stays in
   `ContainerCreating` with a `FailedMount` event naming the Secret.
3. **recovery**: the HelmRelease upgraded again, hooks included (`flux reconcile ... --force`): a new Secret,
   `kubernetes.io/tls ca.crt,tls.crt,tls.key` only, the webhooks trusting it, the webhook denying an invalid rule, the
   targets as before; `live-check.sh secret` reports the missing legacy entries.
4. **rollback without deleting it**: the old chart's operator crash-loops on that Secret (it reads `/cert/cert`),
   and `live-check.sh secret` says so.
5. **rollback as the README says**: Secret deleted, the HelmRelease upgraded again (its pre-upgrade hook creates an
   `Opaque ca,cert,key` Secret), the crash-looping pod restarted: the operator reads `/cert/cert`, the webhook
   trusts the new CA and denies an invalid rule, the targets are back.

```bash
bash tests/observability-webhook-recovery/ci.sh   # Docker, kubectl, node, curl, jq, openssl, git on PATH
```
