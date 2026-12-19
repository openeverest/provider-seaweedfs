# SeaweedFS Provider

> [!WARNING]
> **MVP.** This provider is an early prototype. OpenEverest v2 and this provider are under
> active development. CRD schemas, chart values and defaults change frequently, including in
> breaking ways, and there is no supported upgrade path between versions yet. Not for
> production use.

<!-- Remove the MVP banner and the status badge when the provider leaves MVP. -->

[![Status](https://img.shields.io/badge/status-MVP-orange)](https://github.com/openeverest/openeverest)
[![CI](https://github.com/openeverest/provider-seaweedfs/actions/workflows/CI.yaml/badge.svg?branch=main)](https://github.com/openeverest/provider-seaweedfs/actions/workflows/CI.yaml)
[![Release](https://img.shields.io/github/v/release/openeverest/provider-seaweedfs)](https://github.com/openeverest/provider-seaweedfs/releases)
[![Go Reference](https://pkg.go.dev/badge/github.com/openeverest/provider-seaweedfs.svg)](https://pkg.go.dev/github.com/openeverest/provider-seaweedfs)
[![License](https://img.shields.io/badge/license-Apache%202.0-blue)](LICENSE)

Run **SeaweedFS** — distributed object storage with an S3-compatible gateway — on Kubernetes
through [OpenEverest](https://github.com/openeverest/openeverest), backed by the
[`seaweedfs-operator`](https://github.com/seaweedfs/seaweedfs-operator).

## What this is

OpenEverest providers translate a single, technology-agnostic `Instance` custom resource into
the native custom resources of an upstream Kubernetes operator — for databases, but equally
for caches, message queues, object storage, or model-serving runtimes. This repository is the
provider for **SeaweedFS**: it owns the technology-specific knowledge — topologies, versions,
and component layout — so that users, the API server, and the UI stay technology-agnostic.

SeaweedFS is **not a database**. It is a distributed file system and object store (masters,
volume servers, filer, and an optional S3 gateway). This provider provisions that stack; it
does not manage relational or document data stores.

> [!IMPORTANT]
> **This provider is not standalone.** It requires an OpenEverest installation (core CRDs and
> controller) in the cluster. Installing this chart on its own does nothing.
> See [Install OpenEverest](https://openeverest.io/documentation/current/quick-install.html).

```mermaid
flowchart LR
    U([User / API / UI]) -->|creates| I["Instance<br/>core.openeverest.io"]
    I --> P["provider-seaweedfs<br/>(this repository)"]
    P -->|reconciles into| O["Seaweed CR<br/>seaweed.seaweedfs.com"]
    O --> W["seaweedfs-operator"]
    W --> R[("Master, Volume,<br/>Filer, S3 workloads")]
    P -->|status, endpoints| I
```

The provider watches `Instance` resources whose `spec.providerRef.name` is
`provider-seaweedfs`, and reports workload health back onto `Instance.status`. It never
manages pods directly — all lifecycle work is delegated to the operator.

## Compatibility

| provider-seaweedfs | OpenEverest | seaweedfs-operator | Kubernetes |
|---|---|---|---|
| `0.4.x` | `2.0.0-alpha.2` | chart `0.2.3` (image `1.0.50`) | `1.32` – `1.34` |
| `0.3.x` | `2.0.0-alpha.1` | chart `0.1.48` (image `1.0.45`) | `1.32` – `1.34` |
| `0.2.x` (MVP) | `2.0.0-dev.x` | chart `0.1.48` (image `1.0.45`) | `1.30` – `1.34` |
| `0.1.x` (MVP) | `2.0.0-dev.x` | chart `0.1.41` (image `1.0.38`) | `1.30` – `1.34` |

Each chart also names the OpenEverest it is built for, in the
`openeverest.io/contract-version` annotation of its `Chart.yaml`, which
`make generate` writes. A Helm install on an OpenEverest that does not serve
that version fails, and a build applied any other way waits, unready, until
OpenEverest serves it; see [Installation](#installation).

The chart dependency installs `chrislusf/seaweedfs-operator:1.0.50`. The provider binary
compiles against the Go module pin in [go.mod](go.mod)
(`v0.0.0-20261215053838-acce2c023cbe`, chart tag `seaweedfs-operator-0.2.3`).

## Capabilities

What you can do to a running instance through the `Instance` API today. This is an MVP:
several capabilities are stubbed or not wired yet.

| Capability | Status | Notes |
|---|---|---|
| Provisioning | ✅ | Creates a `Seaweed` CR with master, volume, filer, and S3 components |
| Horizontal scaling | ✅ | Per-component `spec.components.*.replicas` (master must be odd) |
| Vertical scaling (CPU / memory) | ✅ | `spec.components.*.resources` (requests and limits) is copied onto master, volume, filer, and S3 |
| Version selection | ✅ | `spec.version` / component image from [definition/versions.yaml](definition/versions.yaml) |
| High availability | ⚠️ | Replica counts are passed through. Data copies follow `topology.parameters.replication` (`master.defaultReplication`); empty uses `001` with at least 2 volume servers, otherwise `000`. Placements that need another data center or rack are rejected. Two filers by default so S3 survives a filer restart or node failure; see [Filer high availability](docs/README.md#filer-high-availability) |
| Disruption budgets | ✅ | One `PodDisruptionBudget` per component (`<name>-<component>-pdb`) with `maxUnavailable: 1` |
| Custom configuration | ✅ | Master `masterVolumeSizeLimitMB` and `volumeGrowthCount`; topology `replication` and `volumeServerDiskCount`; volume `maxVolumeCounts` (automatic when unset); filer `maxMB`; S3 `port` / `domainName` / Ingress; JWT signing via `topology.parameters.securityConfig`. See [Volume slots and buckets](docs/README.md#volume-slots-and-buckets) |
| S3 service exposure | ✅ | `spec.components.s3.service.serviceType`: ClusterIP, NodePort, or LoadBalancer. `loadBalancerService.sourceRanges` is rejected. Only S3 can be exposed |
| Admin UI | ✅ | Off unless `topology.parameters.admin.enabled` is true. Secret `<instance>-admin-credentials`, ClusterIP Service `<instance>-admin` port 23646; see [Usage](docs/README.md#usage) |
| Monitoring | ✅ | OpenEverest monitoring contract via `spec.monitoring.destinations`; see [Monitoring](docs/README.md#monitoring) |
| TLS | ✅ | `spec.parameters.tls` (`mode`, certificate source, `internalTLS`); see [TLS](docs/README.md#tls) |
| Validation at admission | ✅ | Instance admission webhook rejects invalid specs at write time; cluster-dependent rules warn at admission and block reconcile with `InvalidReference` until fixed |
| Status / readiness | ✅ | Converged once the Seaweed `Ready` condition is true and TLS Secret / LoadBalancer / Ingress are in place when configured |
| Connection details | ✅ | Publishes in-cluster S3 endpoint and admin S3 credentials on Ready; NodePort / LoadBalancer / Ingress add `externalEndpointURL` |
| S3 authentication | ✅ | Always on. Admin access key pair in Secret `<name>-s3-config`; see [S3 credentials](docs/README.md#s3-credentials) |
| Pod scheduling | ✅ | `schedulingPolicy` affinity, nodeSelector, tolerations and schedulerName on each Seaweed component. Master, volume and filer prefer separate nodes (preferred anti-affinity on hostname, weight 100); `affinity: {}` opts out. S3 has no default affinity. `topologySpreadConstraints` is rejected |

Stateful workloads additionally report:

| Capability | Status | Notes |
|---|---|---|
| Persistent storage | ✅ | Volume/filer `storage.size` required; optional master `storage.size`. Optional per-component `storage.storageClass` |
| Storage expansion | ✅ | Volume, filer, and master `storage.size` can grow when the StorageClass allows expansion. Shrinks and certain master/class changes are rejected; see [Troubleshooting](docs/README.md#troubleshooting) |
| Backups | ⚠️ | On-demand and scheduled filer-metadata snapshots via `SeaweedBackup` (`seaweedfs-filer-meta`); see [Backups](docs/README.md#backups) |
| Restore | ❌ | Not implemented. `SyncRestore` fails with a clear message; `SeaweedRestore` is not created yet |

## Installation

The Helm chart and container image are published to GHCR on every tagged
[release](https://github.com/openeverest/provider-seaweedfs/releases). Pick a
version from the releases page:

```bash
helm install provider-seaweedfs \
  oci://ghcr.io/openeverest/charts/provider-seaweedfs \
  --version <version> \
  --namespace everest-system \
  --create-namespace
```

- The `seaweedfs-operator` (and its CRDs) is bundled as a chart dependency and is installed
  automatically when `seaweedfs-operator.enabled` is `true` (the default). Set it to `false`
  to use an externally managed install instead.
- The chart registers an admission webhook, so an invalid `Instance` is rejected when it is
  written. Its serving certificate is generated by the chart and kept across upgrades; set
  `admission.certManager.enabled=true` to have cert-manager issue it, or supply one through
  `admission.certs`.
- The chart installs a `ClusterInstancePreset` `seaweedfs-standalone` (3 masters, 2 volume
  servers with 10Gi, 2 filers with 1Gi, 1 S3 gateway). Change or disable it under `presets` in
  the chart values; `provider.shortName` prefixes its name.

To run unreleased changes from `main`:

```bash
make helm-deps
helm install provider-seaweedfs charts/provider-seaweedfs \
  --namespace everest-system \
  --create-namespace
```

With Helm or Flux, the install fails, before anything is applied, when the
OpenEverest in the cluster does not serve the OpenEverest the chart is built
for, and the error names the OpenEverest it needs. Argo CD, and any tool that
applies pre-rendered manifests, renders the chart without reading the cluster,
so that check passes there. Whichever tool applies it, a new build of the
provider that the installed OpenEverest does not support stays running but
unready until OpenEverest does, with a Warning Event on the `Provider` that says
why (see [Troubleshooting](docs/README.md#troubleshooting)). Under the default `RollingUpdate`
strategy, the previous build, if any, keeps serving meanwhile.

To install anyway, set `compatibility.acknowledge.coreVersion` to the
OpenEverest version the cluster runs, which the error also names. The chart
writes it on the `Provider`, its `BackupClass` and the presets as
`openeverest.io/compatibility-acknowledged`, and the provider reads it on its
`Provider` at startup, so it lets a held build start too. It holds on that
release and on later ones that keep its contract, such as its patch releases,
and expires with the first OpenEverest release that changes the contract, which
is checked again.

The chart sets no annotation for any tool itself: `openeverest.annotations` adds
annotations to the `Provider`, its `BackupClass` and the presets, such as
`argocd.argoproj.io/sync-wave: "-1"` to have Argo CD apply them before the
provider's `Deployment` and the bundled operator.

Upgrade and uninstall:

```bash
helm upgrade provider-seaweedfs \
  oci://ghcr.io/openeverest/charts/provider-seaweedfs --version <version>
helm uninstall provider-seaweedfs --namespace everest-system
```

Uninstalling the chart does **not** delete running `Instance` resources or their data.

## Usage

Verify that the provider registered itself:

```bash
kubectl get providers.core.openeverest.io provider-seaweedfs
```

Create an instance:

```yaml
apiVersion: core.openeverest.io/v1alpha1
kind: Instance
metadata:
  name: seaweedfs-standalone
spec:
  providerRef:
    name: provider-seaweedfs
  components:
    master:
      type: seaweedfs
      version: "4.58"
      image: chrislusf/seaweedfs:4.58
      replicas: 1
    volume:
      type: seaweedfs
      replicas: 1
      storage:
        size: 10Gi
    filer:
      type: seaweedfs
      replicas: 1
      storage:
        size: 1Gi
    s3:
      type: seaweedfs
      replicas: 1
```

Component names are defined by this provider — see [definition/provider.yaml](definition/provider.yaml).
`spec.version` and `spec.topology` are optional; the provider defaults apply.
More examples live in [examples/](examples/), including
[TLS](examples/seaweedfs-standalone-tls.yaml) and
[S3 Ingress](examples/seaweedfs-standalone-s3-ingress.yaml).

Connection secrets, S3 credentials, TLS, monitoring, and backups:
[Usage](docs/README.md#usage).

## Topologies

| Topology | Default | Description |
|---|---|---|
| `standalone` | ✅ | Single SeaweedFS deployment with master, volume, filer, and S3 gateway components |

## Versions

| Version bundle | Default | seaweedfs |
|---|---|---|
| `4.58` | ✅ | `4.58` (`chrislusf/seaweedfs:4.58`) |
| `4.54` | | `4.54` (`chrislusf/seaweedfs:4.54`) |
| `4.48` | | `4.48` (`chrislusf/seaweedfs:4.48`) |
| `4.47` | | `4.47` (`chrislusf/seaweedfs:4.47`). One filer only; see [Filer high availability](docs/README.md#filer-high-availability) |

Source of truth: [definition/versions.yaml](definition/versions.yaml).

## Development

Requires Go (see [go.mod](go.mod)), Docker, Helm, kubectl, and a Kubernetes cluster you can
reach. [dev/README.md](dev/README.md) covers the environment end to end: the recommended
local k3d setup, running against a cluster you already have, and every `dev/.env` setting.

```bash
make k3d-cluster-up    # local k3d cluster
make generate          # RBAC, provider spec, Helm chart sync, OpenEverest stamp
make run               # run the provider locally against the cluster
make test              # unit tests
make helm-install      # install chart (+ seaweedfs-operator dependency)
make test-integration  # chainsaw suites under test/integration/
make dev-up            # k3d + Tilt (live-reload provider + OpenEverest)
make k3d-cluster-down
```

`make help` lists every target. `make verify` fails when generated files are stale or the
chart is not stamped with the OpenEverest the provider is built against — run
`make generate` and commit the result.

The provider contract (`Validate` / `Sync` / `Status` / `Cleanup`), RBAC markers, watches,
and code generation are documented once for all providers in
[PROVIDER_DEVELOPMENT.md](https://github.com/openeverest/provider-sdk/blob/main/PROVIDER_DEVELOPMENT.md).

Layout, test matrix, CI, and releasing: [Development](docs/README.md#development).

## Documentation

- [Provider documentation](docs/README.md) — TLS, backups, monitoring, configuration, troubleshooting
- [seaweedfs-operator](https://github.com/seaweedfs/seaweedfs-operator)
- Examples: [examples/](examples/)

## Contributing

Issues and pull requests are welcome. See
[PROVIDER_DEVELOPMENT.md](https://github.com/openeverest/provider-sdk/blob/main/PROVIDER_DEVELOPMENT.md)
and the [OpenEverest Code of Conduct](https://github.com/openeverest/openeverest/blob/main/CODE_OF_CONDUCT.md).

## Security

Report vulnerabilities per the [OpenEverest security policy](https://github.com/openeverest/openeverest/blob/main/SECURITY.md).
Please do not open public issues for security reports.

## License

Apache License 2.0 — see [LICENSE](LICENSE) for details.
