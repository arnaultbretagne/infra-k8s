# cnpg-barman

That the CloudNativePG operator and the Barman Cloud plugin pinned in
`infrastructure/controllers/cloudnativepg/` archive WAL through each of the three pairings a Flux rollout of those
pins goes through (the pair before the pins, the pinned operator with the old plugin, the pins), and that the two
pairings with the pinned operator also recover a new Cluster from the object store. The pair before the pins is
checked for archiving only: it is what runs today.

Nothing else tests the pinned pairings before merge: the restore drills (`apps/*/restore-test.yaml`) run
`barman-cloud-restore` directly, and a `data: restore` preview uses the operator already on the cluster.

`ci.sh`, on a disposable kind cluster (Kubernetes 1.36.4, the cluster's):

1. installs cert-manager at its pin, with the cluster's values (Gateway API off: kind has no Gateway API CRDs),
   then the pair that ran before the pins (`FROM_CNPG_CHART`, `FROM_PLUGIN_CHART`), with the cluster's values;
2. creates a throwaway S3 (`s3.yaml`, RustFS as the plugin's own e2e runs it) and a Cluster shaped as the
   cluster's databases (`cluster.yaml`: one instance, `postgresql:17.4`, WAL `zstd`, data `gzip`);
3. **today's pair**: a row, `pg_switch_wal()`, and that segment archived (`pg_stat_archiver`);
4. **the operator upgrade** to the pinned `cloudnative-pg` chart, the plugin still on its old chart: Flux runs
   this pairing first, since `plugin-barman-cloud` `dependsOn` `cloudnative-pg`. It waits for the Pod to roll to
   the new operator, then: WAL archived from the new Pod; a base backup through the plugin; a row only in the
   WAL archive; a new Cluster recovered from the object store (`restore.yaml`) holding every row, restored in its
   Pod's `bootstrap-instance` init container with no bootstrap Job (CloudNativePG 1.31);
5. **the plugin upgrade** to the pinned `plugin-barman-cloud` chart: the same once the Pod has rolled to the new
   sidecar.

Each step prints `✔`, or `✖` with the cluster's state and the operator's and plugin's logs, and exits 1.

The tests workflow runs it when the CNPG, plugin or cert-manager pins or their sources change (`ci.paths`). By hand,
from this folder, with Docker and kubectl on `PATH`:

```bash
bash ci.sh
```

Once the pins have rolled out, move `FROM_CNPG_CHART` and `FROM_PLUGIN_CHART` to them, so that the next upgrade
starts from what runs.
