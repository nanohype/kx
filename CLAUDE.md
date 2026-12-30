# kx

Local Kubernetes (kind) that mirrors the chart catalog from [`eks-gitops`](https://github.com/nanohype/eks-gitops). Daily-driver for any build that targets the same stack in production.

## Operating model

- **Workspace, not curriculum.** No `labs/`, no walkthroughs, no "break it on purpose" exercises. The user lives in this cluster across many projects; learning happens through use.
- **Always-complete.** `task up` brings the cluster and the core stack online. No "now install cert-manager yourself."
- **Core + opt-in slices.** Core (always on): gateway-api CRDs, cilium (with Ingress and Gateway API enabled), prometheus-operator-crds, cert-manager, trust-manager, metrics-server, reloader, argo-cd (idle). Opt-in slices in `stack/<slice>/`: observability, security, autoscaling, argo-platform, secrets, data, ai-platform.
- **Convention-based project attachment.** kx has no project registry. Projects live wherever they live and target the `kind-kx` context with their own namespace, through kx's kubeconfig at `.kube/config` (or a `kind export kubeconfig --name kx` of their own).
- **kx acts on kind-kx and nothing else.** The cluster's kubeconfig lives in `.kube/config` at the repo root, which `task up` writes and `task down` removes. kx never reads, writes or switches the context of the user's own kubeconfig.
- **ArgoCD installed but idle.** It's part of the stack to learn against, but it does not own the addon lifecycle. No App-of-Apps Application is created by `task up`.

## Substitutes are invisible

When an eks-gitops addon is AWS-specific, the local equivalent goes in the most natural directory under its own name (cloudnative-pg, standing in for Aurora, is `stack/data/cloudnative-pg`, not `stack/substitutes/...`). The swap is documented inside the addon's `install.sh`, not on the README. The user-facing stack mirrors production names.

Local mappings:

| eks-gitops | kx | Note |
|---|---|---|
| aws-load-balancer-controller | cilium (Ingress + Gateway API) | Different product, same role. The same Cilium chart as the CNI serves Ingress, from one listener on the host network of the `ingress-ready` node, which kind maps to `localhost:80`/`:443` |
| external-secrets (AWS SM) | external-secrets (kubernetes provider) | Same chart, swap provider |
| external-dns (Route53) | (not installed by default; coredns RFC2136 if needed) | Add to data/ slice if a project requires it |
| velero (S3) | velero + seaweedfs | Same Velero, S3-compatible backend |
| karpenter / karpenter-resources | (not applicable on kind) | No EC2 to provision |
| kube-state-metrics (standalone) | kube-prometheus-stack | In-cluster Prometheus/Alertmanager/Grafana replace AMP + Amazon Managed Grafana; kube-state-metrics, which eks-gitops runs as a standalone chart, ships bundled in the stack here, as node-exporter does |
| opentelemetry-collector (the OTLP gateway) | `stack/observability/otel-collector` | Same chart and pin, same gateway mode, same `telemetry.monitoring.svc` Service alias tenant charts wire against. Only the export leg differs, because kx has no AWS: metrics remote-write to the in-cluster Prometheus (`enableRemoteWriteReceiver`) instead of AMP with SigV4, and logs go to the Loki single-binary Service rather than the gateway kx disables. Traces to Tempo are identical |
| grafana-operator (reconciles into external Amazon Managed Grafana) | grafana-operator | Same chart. It reconciles into whatever instance a `Grafana` CR names, and kx installs none: a project that wants its dashboards in the kube-prometheus-stack Grafana supplies a `Grafana` CR whose `external` block carries that Grafana's URL and admin credential |

eks-agent-platform mirror (these are direct mirrors, not substitutes):

| eks-agent-platform | kx | Note |
|---|---|---|
| envoy-ai-gateway-crds (ns envoy-gateway-system) | stack/ai-platform/envoy-ai-gateway-crds | Same OCI chart and pin. Its own release because the AI-layer chart does not ship its CRDs |
| envoy-gateway-crds (gateway.envoyproxy.io, cluster-scoped) | stack/ai-platform/envoy-gateway-crds | Same OCI chart and pin, Envoy Gateway half only; the Gateway API half stays off because stack/core/gateway-api-crds owns those CRDs. Rendered with `helm template` and applied server-side rather than installed as a release: the chart is too large for the Secret helm stores a release in, which is also how upstream installs it. Its uninstall.sh deletes the group's CRDs, after the controller is gone |
| envoy-gateway (ns envoy-gateway-system) | stack/ai-platform/envoy-gateway | Same OCI chart and values, including `GatewayNamespace` deploy mode — each tenant's Envoy runs in the tenant namespace, so the topology under test matches production |
| envoy-ai-gateway (ns envoy-gateway-system) | stack/ai-platform/envoy-ai-gateway | Same OCI chart, single controller replica. No credential in this slice either side: on the cluster a BackendSecurityPolicy names a region and Pod Identity supplies the rest; locally there is no association, so credentials come from the opt-in `bedrock-credentials` slice below |
| (Pod Identity association on the tenant ServiceAccount) | stack/ai-platform/bedrock-credentials | Opt-in, local-only, needs the security slice. A Kyverno GeneratingPolicy clones a credentials Secret into each `tenants-*` namespace and a MutatingPolicy adds it to the gateway's `ai-gateway-extproc` sidecar — the container that evaluates the AWS credential chain, since Envoy AI Gateway resolves credentials and SigV4-signs in its external processor rather than in Envoy. The sidecar is declared native, so it lives under `initContainers`. Mutating at admission rather than patching, because Envoy Gateway regenerates the data plane from the EnvoyProxy and a patch is reconciled away. Only the sidecar carries the reference: envoy signs nothing. The slice refuses credentials with no expiry, records the session's expiry on the Secret for `credentials:verify` to report, and states its residual risk, Kyverno's cluster-wide Secret access while it is installed, in `docs/threat-model.md` |
| operator (ns eks-agent-platform) | stack/ai-platform/operator | Built from the sibling eks-agent-platform checkout + kind-loaded (image isn't published); `--disable-aws`, cilium netpol. Override the repo path with `KX_EKS_AGENT_PLATFORM_DIR` |
| nvidia-gpu-operator / nvidia-dra-driver / aws-neuron-device-plugin | (not applicable) | No GPUs on kind |

eks-gitops policy mirror — `stack/security/kyverno-policies` applies the `eks-gitops/policies/kyverno/identity/` and `eks-gitops/policies/kyverno/networking/` groups unmodified, from the sibling eks-gitops checkout as it stands. Override the repo path with `KX_EKS_GITOPS_DIR`. `supply-chain` stays out, because it verifies image signatures and kx builds the operator image itself, unsigned. The rules match only the namespaces the eks-agent-platform operator creates.

eks-gitops catalog mirror — `stack/data/druid/` runs the production chart (`eks-gitops/catalog/druid/chart/`) **unmodified** via a post-renderer (`stack/data/druid/post-renderer.py`) that strips EKS-only resources:

- **Chart drift policy:** when the upstream chart changes (eks-gitops), re-render and verify the post-renderer still cleanly removes what it expects. The post-renderer skips kinds `NodePool`, `EC2NodeClass`, `ExternalSecret` and strips nodeSelector labels in the set `karpenter.k8s.aws/instance-family`, `karpenter.sh/capacity-type`, `eks.amazonaws.com/nodegroup`, plus the chart helper's hard-coded `kubernetes.io/arch` and `kubernetes.io/os`. If the upstream chart adds new EKS-only resources, extend the skip list, and this sentence with it: `check-slice-integrity.py` holds the two to each other.
- **Secret shape:** the chart's helper expects a Secret named `<hostedId>-<release>-druid-metadata` with keys `username/password/host/dbname`. `install.sh` pipes CNPG's generated `druid-metadata-app` Secret through `stack/data/druid/metadata-secret.py`, which rewrites it into this shape — do not change naming on either side without updating both.
- **S3 endpoint and buckets:** `values-local.yaml`'s `runtime:` adds `druid.s3.endpoint.url=http://seaweedfs-all-in-one.seaweedfs.svc.cluster.local:8333` + path-style + http, and `install.sh` composes those lines onto the catalog's runtime string with `stack/data/druid/runtime-values.py`. The three buckets it names are created by `stack/data/seaweedfs/values.yaml`'s `createBuckets`. If the object store moves, its Service is renamed or a bucket is renamed, update both.

## Labels on kx's own manifests

The org `resource-tagging` standard's required k8s label tier binds tenant
workloads — the three kinds the eks-gitops `require-labels` ValidatingPolicy
matches, Deployment, StatefulSet and DaemonSet, outside the platform-managed
namespaces. kx's own manifests are cluster fixtures, not tenant workloads, and
none of them is one of those kinds. A production cluster would not match them
either, so stamping the org tier here would make kx diverge from the shape it
exists to mirror.

Upstream chart output carries whatever labels its chart carries; kx does not
add to it.

## File conventions

Every addon directory has an `install.sh`, and every addon that overrides chart
defaults has a `values.yaml` beside it:
- `install.sh` — explicit `helm repo add` + `helm upgrade --install` with version pinned and an explicit `--timeout`. Idempotent. Read top-to-bottom by the user before running. Every call that leaves the machine names its bound: kubectl carries `--request-timeout` (and `--timeout` on `wait`, `rollout status` and `delete`), curl carries `--max-time`, and docker, kind, helm's read verbs, the aws CLI and the JavaScript package runners (pnpm, npm, npx, yarn) run under `cluster/deadline.sh`. So does every `helm upgrade --install` and `helm template`, with a limit past its `--timeout` (that timeout starts once the chart has arrived, and the deadline bounds the fetch before it): `deadline 900` for the usual `--timeout 10m`. `check-slice-integrity.py` refuses an unbounded one, a deadline that does not outlast the command's own `--timeout`, and a gate's `subprocess` call without `timeout=`.
- `values.yaml` — local-only deltas from chart defaults. **Do not copy values from eks-gitops** — those assume IRSA, ENI, NLB, etc.

Two files is the shape to reach for, not a rule the tree satisfies everywhere.
An addon that takes chart defaults whole carries no `values.yaml`, and an addon
whose install applies manifests of its own carries those too. Anything beyond
`install.sh` + `values.yaml` earns its place by being applied or run by that
`install.sh` — a file in an addon directory that nothing applies is dead.

Python an installer needs is a `.py` file beside it that `install.sh` runs,
never a `python3 -c` string or a heredoc. Nothing in CI runs an installer, so a
program in a shell string meets its first parser on a workstation; as a file,
the lint job reads it and `check-slice-integrity.py` compiles it, and that
script refuses Python run from a string or stdin in any shell script or
Taskfile. Its tests go under `tests/installers/` and reach every line and every
branch: `scripts/python-test.sh`, which the test job runs, holds the run to the
floors `pyproject.toml` states, and every helper under `stack/` is held to all of
its lines and branches on its own, so a helper added without tests fails there.
The library the gates share, under `scripts/gatelib/`, is held the same way,
each file to every line and branch. The gates themselves are held together,
lines and branches read apart, through their own controls and the tests of their
logic under `tests/gates/`, to a ratchet: their coverage as last recorded, never
under the minimum lines and branches `pyproject.toml` states, raised when it
rises and never lowered.

An addon whose chart cannot be stored as a helm release renders it with
`helm template` into a server-side `kubectl apply` instead, and carries an
`uninstall.sh` that the slice's disable runs (envoy-gateway-crds).

## Taskfile model

- Top-level: `task up | down | reset | status | stack:* | port-forward:* | test:*`
- Per-slice: `stack/<slice>/Taskfile.yaml` provides `enable` and `disable` targets that loop over the slice's addons
- Slice enable runs `install.sh` per addon in order; disable runs `helm uninstall` per addon, or the addon's `uninstall.sh` where there is no release to uninstall (envoy-gateway-crds, bedrock-credentials). kyverno-policies needs neither: its policies go with the CRDs in the kyverno release
- Every script that reaches the cluster sources `cluster/kubeconfig.sh` right after it sets `SCRIPT_DIR`, and every Taskfile command that runs kubectl, helm or kind carries `KUBECONFIG='{{.ROOT_DIR}}/.kube/config'` itself. A Taskfile's `env:` cannot do this, because it never overrides a `KUBECONFIG` the shell already exports. `check-slice-integrity.py` refuses a command that reaches a cluster without its binding

## CI

`.github/workflows/ci.yml` asks only questions whose answer is a fact about the
commit, and its merge gate requires each of these jobs. `check-slice-integrity.py`
holds this table to the gate's `needs`, both ways.

| Job | Holds |
|---|---|
| `lint` | the linters and static checks over the tree, and the prose a change adds, listed for a reader |
| `renovate-coverage` | every chart pin is watched by a Renovate manager, every chart the catalog pins is held until the catalog moves it, and `renovate-config-validator --strict` accepts `renovate.json` |
| `chart-provenance` | every chart pin has a provenance record, and every record a pin |
| `mirror` | every chart pin matches the eks-gitops catalog at the recorded ref, or is a declared divergence |
| `render` | the tree's invariants, then every slice rendered clusterless at its pinned version and held to the gates that read a render, against schemas vendored under `schemas/` by `scripts/vendor-schemas.py`, so nothing is read over the network |
| `kyverno` | the Kyverno policies behave as their suites under `tests/kyverno` specify |
| `test` | the Python tests pass under the coverage floors `pyproject.toml` states |

The questions whose answer changes without this repository changing — has a
chart been deprecated upstream, do the pinned images carry a CRITICAL, has the
catalog moved past the pin, has the eks-agent-platform sibling — run on a
schedule in their own workflows, because asking them on the blocking path
reddens pull requests that did not cause them.

Every tool a workflow installs is pinned to a version and checked against a
recorded digest: the Python tools from `.github/lint-requirements.txt`,
`.github/gate-requirements.txt` and `.github/test-requirements.txt` with
`--require-hashes`, helm through `.github/actions/helm`, each binary from its
release with a sha256, and Renovate's config validator from its image by tag and
digest.

## What NOT to do

- Don't add helmfile, helm-secrets, helm wrappers, or "easier" automation — explicit install scripts are the point
- Don't copy eks-gitops values wholesale into a `values-local.yaml` — extract only what makes sense locally, into `values.yaml`
- Don't add ArgoCD App-of-Apps or ApplicationSets that point at the local stack — argo-cd is idle by design
- Don't add a `labs/`, `tutorial/`, `lessons/` or similar curriculum directory — this is a workspace, not a curriculum
- Don't add a `substitutes/` directory or surface the cloud/local swap as a feature — the swap belongs inside the addon's `install.sh`
- Don't add CI that needs a live cluster or cloud credentials. Anything that requires a running kind cluster stays a local `task` target
- Don't pin chart versions from memory — `helm search repo <chart>` and pin to current at scaffold time
- Don't speculatively add charts. These are conscious omissions for a web/AI/infra/devops focus (not ML) — NOT missing. Skip until a specific project needs them: Vault, Crossplane, Flux, Tekton, Linkerd, Istio, Harbor, Longhorn, Rook-Ceph, Kubeflow, KServe, Seldon, Triton, vLLM, Kueue, JupyterHub, LiteLLM, Langfuse, Ollama, Qdrant, Weaviate, Milvus.

## Related repos

- [`landing-zone`](https://github.com/nanohype/landing-zone) — Tofu/Terragrunt cloud infra (the cloud-side of "task up")
- [`eks-gitops`](https://github.com/nanohype/eks-gitops) — production ArgoCD/Helm config kx mirrors
