# SeaweedFS Provider documentation

Detailed provider guides. Overview, compatibility, capability tables, installation,
topologies, versions, and a minimal usage example live in the
[root README](../README.md). Operator concepts:
[seaweedfs-operator](https://github.com/seaweedfs/seaweedfs-operator).

## Table of contents

- [Usage](#usage)
  - [Connection details](#connection-details)
  - [S3 credentials](#s3-credentials)
  - [Admin UI](#admin-ui)
  - [Backups to SeaweedFS](#backups-to-seaweedfs)
- [Backups](#backups)
- [TLS](#tls)
  - [Upgrading TLS settings from 0.3.x](#upgrading-tls-settings-from-03x)
- [Filer high availability](#filer-high-availability)
- [Volume slots and buckets](#volume-slots-and-buckets)
- [Monitoring](#monitoring)
- [Configuration](#configuration)
- [Development](#development)
  - [Layout](#layout)
  - [Testing](#testing)
- [Troubleshooting](#troubleshooting)

## Usage

TLS is configured in `spec.parameters.tls` (see [TLS](#tls)):

```yaml
spec:
  parameters:
    tls:
      mode: preferTLS          # default; requireTLS or disabled
      internalTLS: true        # gRPC mTLS between components (requires cert-manager)
      # issuer:                # optional cert-manager issuer
      #   name: my-ca-issuer
      #   kind: ClusterIssuer
```

The S3 gateway is HTTPS on port 8334 unless `spec.parameters.tls.mode` is
`disabled`. Expose it outside the cluster (NodePort / LoadBalancer), or terminate
a public name at an Ingress — see [examples/seaweedfs-standalone-s3-ingress.yaml](../examples/seaweedfs-standalone-s3-ingress.yaml):

```yaml
spec:
  components:
    s3:
      type: seaweedfs
      replicas: 1
      service:
        type: LoadBalancer   # or NodePort
      # parameters:
      #   ingress:
      #     enabled: true
      #     host: s3.example.com
      #     tls:
      #       secretName: seaweed-s3-tls
```

Watch it come up:

```bash
kubectl get instance seaweedfs-standalone -w
kubectl get seaweed -A
```

### Connection details

When the Instance is Ready, connection details are published to Secret
`<instance-name>-conn` from the operator-managed S3 Service (`<name>-s3`). They
include host, port 8334, an `https://` URI, the admin S3 credentials,
`forcePathStyle=true`, `verifyTLS` and `ca.crt` (see [TLS](#tls)).

NodePort and LoadBalancer publish `externalEndpointURL` on the same scheme as the
in-cluster endpoint, with `externalVerifyTLS` equal to `verifyTLS`. Ingress TLS
publishes `externalEndpointURL=https://<host>` and uses `ingress.tls.verifyTLS`
(default `true`). The Instance is not `Ready` until a LoadBalancer ingress address
appears (or until the S3 certificate / Ingress exists when those are enabled).

Optional JWT signing for volume/filer (`topology.parameters.securityConfig`) is
supported via YAML/API only — there is no UI for it yet.

### S3 credentials

The S3 gateway never accepts anonymous requests. On first sync the provider
creates Secret `<name>-s3-config`, owned by the Instance, with:

| Key | Content |
|---|---|
| `AWS_ACCESS_KEY_ID` | Admin access key (20 characters, generated) |
| `AWS_SECRET_ACCESS_KEY` | Admin secret key (40 characters, generated) |
| `s3.json` | SeaweedFS identities file built from the keys above, passed to `weed s3 -config` |

The same keys are published in `<name>-conn` as `username` / `password` (shown
in the OpenEverest UI) and as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`:

```bash
kubectl get secret seaweedfs-standalone-conn -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d
kubectl get secret seaweedfs-standalone-conn -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d
```

- **Bring your own keys:** set `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`
  in `<name>-s3-config` once the provider has created it, as for a rotation.
  A Secret of that name created before the Instance is not taken over: the
  Instance reports `ResourceNotControlled` until the Secret has an owner
  reference to the Instance with `controller: true`. The provider keeps the
  keys and generates only what is missing.
- **Rotate:** edit either key in `<name>-s3-config`. The provider rewrites
  `s3.json` and the S3 gateway pods roll to pick it up. Deleting the Secret
  generates a new key pair the same way.
- The keys are deleted together with the Instance.

### Admin UI

The admin UI is off until you enable it. This provider creates the credentials
Secret; the username is `admin` and the password is generated once and reused:

```yaml
spec:
  topology:
    type: standalone
    parameters:
      admin:
        enabled: true
```

The Secret is `<instance>-admin-credentials` (`adminUser`, `adminPassword`).
Connection details name it in `adminCredentialsSecret` and do not copy the
password. Read it with:

```bash
kubectl get secret <instance>-admin-credentials \
  -o jsonpath='{.data.adminPassword}' | base64 -d; echo
```

The Service is ClusterIP `<instance>-admin` port 23646. Reach it with
`kubectl port-forward svc/<instance>-admin 23646:23646` and open
`http://localhost:23646`. The admin process reads the Secret only at start.
Turning the UI off stops the server and leaves the Secret in place, so turning
it back on keeps the same password. Workers are not created. Operator image
`1.0.40` exits the admin container when `adminPassword` is missing.

### Backups to SeaweedFS

To store OpenEverest database backups in SeaweedFS, create the bucket with the
admin credentials and point a `BackupStorage` at the in-cluster endpoint. A
`BackupStorage` in the same namespace can reference the connection Secret
directly, because it reads `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`:

```yaml
apiVersion: backup.openeverest.io/v1alpha1
kind: BackupStorage
metadata:
  name: seaweedfs-backups
spec:
  backupStorageClassRef:
    name: s3
  location:
    objectStore:
      bucket: seaweedfs-standalone-backups
  parameters:
    region: us-east-1
    endpointURL: https://seaweedfs-standalone-s3.default.svc:8334
    forcePathStyle: true
    implementation: other
  authentication:
    mode: AccessKey
    credentialsSecretRef:
      name: seaweedfs-standalone-conn
  # The CA that signs the gateway certificate (ca.crt in the connection Secret).
  tls:
    ca:
      secretKeyRef:
        name: seaweedfs-standalone-conn
        key: ca.crt
```

Whether a database can use it depends on its BackupClass: one that cannot verify a custom
CA reports the storage as incompatible.

## Backups

On-demand and scheduled filer-metadata snapshots via `SeaweedBackup`
(`seaweedfs-filer-meta`, ProviderManaged). The provider:

- Registers `s3` class `BackupStorage`s on `Seaweed.spec.backup.storages`, each
  writing under the Instance's own path in the bucket
  (`<prefix>/backups/<namespace>/<instance>/<uid>/<storage>`).
- Maps `Instance` schedules to `Seaweed.spec.backup.schedule` (count retention →
  `keep`; time retention rejected; at most 32 schedules).
- Rejects a `BackupStorage` whose `endpointURL` is this Instance's own S3 Service
  DNS or Ingress host (self-mirror loop).
- Reports storages with `tls.ca`, `tls.insecureSkipVerify`, or
  `implementation: gcs` as incompatible with the class on `BackupConfigured`
  (the operator's S3 sink trusts the system store only and cannot reach GCS). A
  storage that is not accepted keeps what the Seaweed cluster already has for it.
- When backup is enabled, Sync also writes one `spec.backup.dataMirror` per
  storage (`filerPath: /`) so `weed filer.backup` can copy the filer tree
  (including the catalog) off-cluster.

That mirror is a **single always-current data copy** (`is_incremental=false`, no
`-doDeleteFiles`): overwrites propagate quickly, deletes are never removed from
the bucket, `keep` prunes only `filer.meta.gz` catalogs (not mirrored bytes),
every mirror pod restart re-uploads the tree (`-initialSnapshot`), and SSE
objects land in the backup bucket as plaintext. "N retained backups" is N
metadata snapshots, not N point-in-time data copies. Mirroring `/` also copies
`/etc` (including any filer-stored S3/IAM identities).

Scheduler-created `SeaweedBackup`s are mirrored as `Backup`s with `scheduleName`,
`deletionPolicy: Retain`, and a `mirrored-from` label; when `keep` prunes the
operator object the mirrored `Backup` is deleted. Deleting a mirrored `Backup`
removes its `SeaweedBackup` (Cleanup + owner-ref GC) and can make the operator
fire an immediate catch-up run if that was the newest for the schedule.
`Succeeded` means the catalog is on the filer
(`/.seaweedfs-operator/backups/<name>/filer.meta.gz`); the data mirror is what
copies it to the bucket. `deletionPolicy: Delete` is rejected; use `Retain`.

Restore is not implemented. `SyncRestore` fails with a clear message;
`SeaweedRestore` is not created yet.

## TLS

All TLS settings live in `spec.parameters.tls`, the shape shared by
OpenEverest providers:

| Field | Default | Meaning |
|-------|---------|---------|
| `mode` | `preferTLS` | `preferTLS`: the S3 gateway serves HTTPS on 8334; with an S3 Ingress it also keeps the HTTP listener on 8333 that the Ingress routes to. `requireTLS`: HTTPS only (operator `httpsOnly`); rejected together with an S3 Ingress, which needs the HTTP listener. `disabled`: plain HTTP on 8333 |
| `certificateSecretName` | – | An existing `kubernetes.io/tls` Secret (with `ca.crt`) the gateway serves. Create-only |
| `issuer` | – | cert-manager issuer (`name`, `kind` `Issuer`/`ClusterIssuer`, `group`). Signs the S3 certificate when `certificateSecretName` is not set, and the internal certificates when `internalTLS` is on. Rejected when it would sign nothing. Create-only |
| `additionalNames` | – | Extra DNS names on the provider-managed or issuer-signed S3 certificate (no IPs). Changing them is a maintenance action, see below |
| `internalTLS` | `false` | gRPC mTLS between master, volume, filer and S3 (operator `spec.tls`). Requires cert-manager; without `issuer` the operator creates a self-signed CA |

Where the S3 certificate comes from:

| Source | When | Secret served | `verifyTLS` |
|--------|------|---------------|-------------|
| Your Secret | `certificateSecretName` set | that Secret | `true` |
| cert-manager | `issuer` set | Certificate / Secret `<instance>-s3-https` | `true` |
| Provider CA | neither | `<instance>-s3-https`, signed by a CA in `<instance>-s3-ca` | `false` |

The certificate covers `<instance>-s3`, `.<namespace>`, `.<namespace>.svc`,
`.<namespace>.svc.cluster.local` and `additionalNames`. The connection Secret
publishes the CA as `ca.crt`, so a client can verify the gateway even with the
provider CA. The provider CA needs no cert-manager.

seaweedfs-operator restarts S3 only when its pod template changes, so a change
to `additionalNames` asks for the maintenance action `tls-names-<hash>`. Once
it is approved (`spec.maintenance.approved`), the certificate is reissued and
the S3 pods roll. `mode` cannot go from TLS to `disabled`, and the S3
certificate source and the internal `issuer` cannot change after creation:
clients and peers trust the CA they started with.

`internalTLS` needs cert-manager; without it the Instance is not `Ready` until
the `<name>-server-tls` Secret appears. seaweedfs-operator detects cert-manager
CRDs once per process — restart it if cert-manager was installed after the
operator started. Do not toggle `internalTLS` on a live cluster: components
roll one by one and TLS/non-TLS peers cannot talk mid-rollout.

### Upgrading TLS settings from 0.3.x

Provider 0.3.x read TLS from other fields. They are now rejected with
`the provider declares no such parameter`:

| 0.3.x | Now |
|-------|-----|
| `components.s3.parameters.https.enabled: false` | `parameters.tls.mode: disabled` |
| `components.s3.parameters.https.secretName` | `parameters.tls.certificateSecretName` |
| `components.s3.parameters.https.verifyTLS` | derived from the source (table above) |
| `topology.parameters.tls.enabled` | `parameters.tls.internalTLS` |
| `topology.parameters.tls.issuerRef` | `parameters.tls.issuer` |

An Instance with none of them needs nothing: the default `preferTLS` serves
what 0.3.x served and the existing self-signed `<instance>-s3-https` is kept
(it is published as `ca.crt`), so nothing restarts. Move any of them in one
update, for example:

```bash
kubectl patch instance my-seaweed --type json -p '[
  {"op": "remove", "path": "/spec/components/s3/parameters/https"},
  {"op": "add", "path": "/spec/parameters", "value": {"tls": {"mode": "disabled"}}}
]'
```

While the stored Instance still has the old fields, that update may set any
`spec.parameters.tls`.

## Filer high availability

The filer holds the metadata for every object, and the S3 gateway cannot serve
any request without it, so the standalone topology runs **two filers by
default**. Each filer keeps the full metadata in its own embedded store (leveldb
on its own volume) and they replicate every change to each other:

- Filers find each other through the master. A new or returning filer copies
  the existing metadata from its peers, then follows their changes.
- S3 gateways discover all filers from the master and route each key to the
  same owner filer, so a write is visible to the next read and listing through
  any gateway.
- One `PodDisruptionBudget` per component lets drains take down one filer at a
  time.

Measured on a 4-node k3d cluster under continuous S3 traffic (PUT, GET and LIST
of a new object every 0.25s):

| Event | 1 filer | 2 filers |
|---|---|---|
| Filer pod restarted (drain, rollout) | All S3 requests fail for ~20s | Reads keep working; some writes stall for up to ~15s |
| Node hosting a filer stops | S3 down until the node returns or the stuck pod is force-deleted (expected: Kubernetes does not replace StatefulSet pods from an unreachable node; not timed) | One request timed out; the other filer took over in ~10s |
| Write through one gateway, read through another | — | 500 of 500 consistent |

More than one filer requires SeaweedFS **4.48 or newer**, and the provider
rejects it on older releases. Before 4.48 a restarting filer dropped up to a
minute of changes from its metadata change log
([seaweedfs/seaweedfs#11359](https://github.com/seaweedfs/seaweedfs/pull/11359)).
A peer filer that was offline at that moment never received them, and S3
returned 404 for objects it had acknowledged.

Not supported yet: a shared external metadata store (PostgreSQL, Redis, etc.).

## Volume slots and buckets

SeaweedFS stores objects in volumes of up to `masterVolumeSizeLimitMB` (1024 MB by
default). Every S3 bucket is its own collection with its own volumes, and each volume
takes one *slot* on every volume server that holds a copy of it. When a server has no
free slot left, new buckets cannot get a volume and uploads to them fail with
`InternalError`.

Two settings decide how many buckets fit:

| Setting | Default | Effect |
|---|---|---|
| Volume `maxVolumeCounts` | Unset (automatic) | Slots per disk. Unset passes `-max=0`, so every volume server sizes its slots from free disk space divided by the volume size limit, rechecked on each heartbeat. Growing `storage.size` adds slots as soon as the filesystem in the pod grows, with no setting change. CSI drivers that expand only offline need the disk reattached first (for example, by rescheduling the pod to another node). A fixed value caps the slots regardless of disk size |
| Master `volumeGrowthCount` | `2` | Logical volumes the master creates at once when a bucket needs space (`master.volume_growth` `copy_1`/`copy_2`/`copy_3` in `master.toml`). Upstream defaults are 7, 6 and 3, so with `001` replication every bucket took 12 slots up front |

With the defaults and `001` replication, a new bucket takes 4 slots (2 volumes × 2
copies), and the filer's own collection takes the first 4. Three volume servers with
20Gi each get 57 slots, so 13 buckets fit before more disk is needed. With the
previous fixed 8 slots per server and upstream growth counts, the same cluster fit 1.
Raise `volumeGrowthCount` for write-heavy buckets that benefit from more parallel
volumes; lower `masterVolumeSizeLimitMB` for many small buckets on small disks.

Changing either setting on a running instance restarts the affected pods one at a
time.

## Monitoring

Monitoring goes through OpenEverest monitoring extensions such as
[monitoring-prometheus](https://github.com/openeverest/monitoring-prometheus) or
[monitoring-victoriametrics](https://github.com/openeverest/monitoring-victoriametrics):

1. Install an extension. It installs a `MonitoringClass`.
2. Create a `MonitoringDestination` of that class in the Instance's namespace.
3. List it on the Instance:

   ```yaml
   spec:
     monitoring:
       destinations:
         - name: prometheus
           destinationRef:
             name: prometheus
   ```

The extension creates the scrape objects from the endpoints the provider publishes in
`status.monitoring.sources.metrics`. The Provider declares the component type `seaweedfs`
with `kind: seaweedfs` and `metrics: Native` (`definition/monitoring.yaml`).

- Every master, volume, filer and S3 gateway pod serves metrics at `:9327/metrics`, on a port
  named `<component>-metrics` (`master-metrics`, `volume-metrics`, …). Nothing is switched on
  when a destination is bound, so binding one restarts nothing. The admin server serves none:
  it is not an Instance component.
- A component's endpoint is published once one of its pods is ready, and stays published
  while later changes roll the pods. It selects the pods by the `core.openeverest.io/instance`
  and `core.openeverest.io/component` labels.
- To scrape with something OpenEverest does not configure (your own `PodMonitor`, an agent),
  read the endpoints from the Instance status. They are published without a destination.
- The S3 `port` cannot be 9327.
- seaweedfs-operator's own ServiceMonitors are turned off (`spec.serviceMonitor.enabled:
  false`, operator image `1.0.43` or newer): they would scrape every pod a second time.

**Upgrading from 0.2.x.** `spec.topology.parameters.metrics` is deprecated and ignored, and
still accepted with a warning, so Instances written by earlier releases keep syncing. Every
component now serves metrics, so the pods of Instances that did not expose them restart once.
The provider deletes the `PodMonitor` `<instance>-prometheus` and `VMPodScrape`
`<instance>-victoriametrics` earlier releases created, and the VictoriaMetrics Operator's
copy of the `PodMonitor` and the `VMServiceScrape`s it converted from seaweedfs-operator's
ServiceMonitors. To keep collecting metrics, list a destination
in `spec.monitoring.destinations`.

For Grafana, SeaweedFS publishes a Kubernetes dashboard,
[grafana_seaweedfs_k8s.json](https://github.com/seaweedfs/seaweedfs/blob/master/other/metrics/grafana_seaweedfs_k8s.json),
that filters by namespace. The bundled operator chart also installs ConfigMap
`seaweedfs-operator-grafana-dashboard` (labelled `grafana_dashboard: "1"` for the
kube-prometheus-stack Grafana sidecar). Its panels expect metrics pushed to a Pushgateway, not
the scraped ones.

## Configuration

- **Chart values:** [charts/provider-seaweedfs/values.yaml](../charts/provider-seaweedfs/values.yaml)
- **Presets:** the chart ships the `ClusterInstancePreset` `seaweedfs-standalone` (3 masters, 2 volume servers with 10Gi, 2 filers with 1Gi, 1 S3 gateway, the UI defaults). Change or disable it with the `presets` value; `provider.shortName` prefixes its name.
- **Instance parameters:** per-component and per-topology schemas under
  [definition/](../definition/), published on the `Provider` resource
  (`kubectl get provider seaweedfs -o yaml`). The provider's admission
  webhook, the API server and the UI validate user input against these schemas.

Sync writes replica counts, CPU and memory resources, volume/filer/master
persistence (including storage class), S3 service type and Ingress, the admin
server when `topology.parameters.admin.enabled` is true (Secret
`<instance>-admin-credentials`, user `admin`, generated password), component
parameters (`masterVolumeSizeLimitMB`, `volumeGrowthCount`, `maxVolumeCounts`, `maxMB`, `port`,
`domainName`), topology `replication` and `volumeServerDiskCount`, S3 HTTPS and
inter-component TLS (`spec.parameters.tls`), JWT signing
(`topology.parameters.securityConfig`), and pod scheduling (affinity,
nodeSelector, tolerations, schedulerName) onto the upstream `Seaweed` CR.
`topologySpreadConstraints` and load-balancer source ranges are rejected.
A larger volume, filer, or master `storage.size` is written through when the
StorageClass already on the Seaweed spec allows expansion. Operator image
`1.0.40` grows the PVCs (see the capabilities table in the
[root README](../README.md#capabilities)). Shrinks are rejected.
Setting master `storage.size` when the master has no disk yet is rejected.
Changing `storage.storageClass` together with a size increase is rejected.
Every component's `metricsPort` is set, and seaweedfs-operator's ServiceMonitors are
turned off (see [Monitoring](#monitoring)).
Backups and restores are not applied.

## Development

Requires Go (see [go.mod](../go.mod)), Docker, Helm, kubectl, and a Kubernetes
cluster you can reach. For local development we recommend [k3d](https://k3d.io)
and [Tilt](https://tilt.dev/) — see [dev/README.md](../dev/README.md).

```bash
make k3d-cluster-up    # local k3d cluster
make generate          # RBAC, provider spec, Helm chart sync, OpenEverest stamp
make run               # run the provider locally against the cluster
make test              # unit tests
make helm-install      # install chart (+ seaweedfs-operator dependency)
make dev-up            # k3d + Tilt (live-reload provider + OpenEverest)
make k3d-cluster-down
```

`make help` lists every target. `make verify` fails when generated files are
stale or the chart is not stamped with the OpenEverest the provider is built
against — run `make generate` and commit the result.

The provider contract (`Validate` / `Sync` / `Status` / `Cleanup`), RBAC
markers, watches, and code generation are documented once for all providers in
[PROVIDER_DEVELOPMENT.md](https://github.com/openeverest/provider-sdk/blob/main/PROVIDER_DEVELOPMENT.md).

### Releasing

The release version is committed before tagging, not stamped at release time:

1. `make bump VERSION=X.Y.Z` sets `version` and `appVersion` in
   `charts/provider-seaweedfs/Chart.yaml` and regenerates, which stamps the
   release into the Provider spec and the BackupClasses the image embeds.
2. Commit the result through a pull request and merge it.
3. Tag `vX.Y.Z` on that commit. A pre-release (`vX.Y.Z-rc1`) needs its own
   bump commit.

On the tag, the image build and the release workflow run
`go tool provider-sdk verify --release --version X.Y.Z` and fail when the
tagged commit carries another release.

### Layout

| Path | Purpose |
|---|---|
| `cmd/provider/` | Entry point |
| `internal/provider/` | `ProviderInterface` implementation, RBAC markers |
| `internal/common/` | Provider and component name constants |
| `definition/` | Provider identity, component types, versions, topologies |
| `charts/provider-seaweedfs/` | Helm chart (`generated/`, the `Chart.yaml` stamp, `templates/_openeverest_contract.tpl` and `templates/openeverest-compat-check.yaml` are produced by `make generate`) |
| `config/rbac/role.yaml` | Generated `ClusterRole` — do not edit |
| `examples/` | Example `Instance` resources |
| `dev/` | k3d cluster config and Tilt setup |

### Testing

- **Unit tests** — `make test`.
- **Integration tests** — [chainsaw](https://kyverno.github.io/chainsaw/) suites in `test/integration/`. The seaweedfs-operator is scaled to 0 and the tests patch `Seaweed` status to simulate it, so they check the provider's mapping and status logic quickly. To run them locally:

  ```bash
  make k3d-cluster-up
  make docker-build load-image install-crds deploy-provider-ci IMG=provider-seaweedfs:ci
  # OpenEverest controller, built from openeverest/openeverest at the core
  # commit pinned in go.mod (`make openeverest-ref`):
  make openeverest-checkout
  (cd _openeverest && make build-controller docker-build-controller)
  make load-openeverest-controller-image
  (cd _openeverest && make deploy-test-controller)
  make test-integration            # or test-integration-core-standalone / -validation / -monitoring-metrics / -backup-on-demand
  ```

## Troubleshooting

```bash
kubectl logs -n everest-system deploy/provider-seaweedfs -f
```

| Symptom | Where to look |
|---|---|
| `Instance` not `Ready` (`Creating` or `ApplyingChanges`) | `kubectl describe instance <name>` conditions, then the provider logs. Common waits: Seaweed Ready, S3 Service, S3 credentials Secret `<name>-s3-config`, LoadBalancer ingress, S3 Ingress, S3 certificate `<name>-s3-https` when `tls.issuer` signs it, or `<name>-server-tls` Secret when `internalTLS` is on |
| S3 requests fail with `AccessDenied` | Requests must be signed with the keys from `<name>-conn` (`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY`). Anonymous access is disabled |
| `Instance` stays `StorageResizing` after a disk increase | `kubectl get pvc -o wide` for `Resizing`. Image `1.0.40` patches the PVC request and leaves the StatefulSet claim template unchanged. `FileSystemResizePending` does not keep the Instance in `StorageResizing`. When the CSI driver only expands offline, restart the pod that mounts the PVC so the kubelet grows the filesystem. An older image only emits Warning event `VolumeClaimTemplatesMismatch` and does not grow the PVC. Deleting the StatefulSet does not resize claims that already exist. Patch each PVC yourself when `allowVolumeExpansion` is true: `kubectl patch pvc <name> --type=merge -p '{"spec":{"resources":{"requests":{"storage":"<size>"}}}}'`. Names are `mount<N>-<instance>-volume-<ordinal>`, `<instance>-filer-<instance>-filer-<ordinal>`, and `<instance>-master-<instance>-master-<ordinal>` |
| Disk increase rejected | The StorageClass needs `allowVolumeExpansion: true`. Shrinking `storage.size` is rejected |
| No `Provider` resource in the cluster | Is the chart installed? Check the provider deployment logs |
| `Instance` ignored entirely | `spec.providerRef.name` must be `seaweedfs` |
| New provider pod running but never `Ready` | It waits until the installed OpenEverest supports this build: the Warning Event in `kubectl describe provider seaweedfs` says why |
| `Seaweed` resource created but no pods | Inspect the `Seaweed` custom resource status — the failure is upstream in the operator |
| TLS (`internalTLS` or `issuer`) enabled but never Ready | Is [cert-manager](https://cert-manager.io) installed? Check Certificates / Secrets `<name>-server-tls` and `<name>-s3-https`. seaweedfs-operator checks for cert-manager CRDs once per process (`sync.Once`); if cert-manager was installed after the operator started, restart the operator |
