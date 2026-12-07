# 0018. SeaweedFS is the local object store

## Status

Accepted.

## Context

Production keeps its objects in S3: Velero's backups, Druid's deep storage,
task logs and MSQ scratch space, and the buckets a tenant declares. kx has no
S3, so the data slice runs an S3-compatible store in the cluster, and Velero's
AWS plugin and Druid's S3 extension point at it with signed requests,
path-style addressing and plain HTTP.

That store was MinIO, from its own chart. The two images the chart renders,
`quay.io/minio/minio` and `quay.io/minio/mc` at their pinned releases, stopped
resolving: quay.io answers `UNAUTHORIZED` for both. The data slice could not
install, and the scheduled image scan could not run either:
`scripts/check-images.py` reports a scan with an image it cannot pull as
"could not run", never as clean.

Whatever replaces it has to serve the S3 API both clients speak, come from a
maintained chart whose images kx can pin and the scan can reach, fit on one
laptop node, and create the buckets its consumers expect without a client
image of its own to pin.

## Decision

The data slice runs SeaweedFS from its own chart, in `stack/data/seaweedfs`,
in the chart's `allInOne` shape: master, volume server, filer and S3 gateway
in one pod, on an emptyDir.

- **Endpoint.** Consumers reach it at
  `http://seaweedfs-all-in-one.seaweedfs.svc.cluster.local:8333`, path-style.
  Velero's backup location and Druid's `druid.s3.*` lines name that endpoint.
- **Credentials.** The gateway requires signed requests. Its identity is a
  local-only key pair set in the chart's `s3.credentials` and repeated in
  Velero's and Druid's values. Nothing publishes the service, so the pair
  is reached only in-cluster or through a port-forward (0005).
- **Buckets.** The chart's post-install hook creates `velero` and Druid's
  `druid-deep-storage`, `druid-index-logs` and `druid-msq`, and skips any that
  exist. Druid's install runs no S3 client.
- **Image.** The pod runs the image the chart tags from its appVersion, so the
  chart pin moves chart and image together and Renovate watches it as it
  watches every chart pin.
- **RBAC.** `global.seaweedfs.createClusterRole` is off. No SeaweedFS binary
  calls the Kubernetes API, and the all-in-one pod does not run as the
  ServiceAccount the role would bind, so the role's pod access in every
  namespace would serve nothing.
- **Mirror.** `stack/upstream.json` declares the chart kx-only, so the mirror
  gate fails if the catalog ever pins it.

## Alternatives

- **MinIO from another image source.** The chart names its own images;
  keeping it means overriding every image it renders and tracking a source
  the chart does not name.
- **The chart's default shape.** Master, volume server and filer as three
  StatefulSets, each writing hostPath directories on the node. That is three
  workloads for one node, and data that outlives an uninstall.
- **A claim instead of an emptyDir.** Objects would survive the pod being
  recreated. kx's object data is disposable, and the next
  `task stack:data:enable` recreates the buckets, so the claim would buy
  little and add state that outlives the release.
- **Pinning the image by digest through `allInOne.imageOverride`.** That is a
  hand pin, and no gate could tie it to the chart's release: the image gate's
  `RELEASED_TOGETHER` pairs a hand-pinned image with a chart-tagged image of
  the same release, and in this shape the chart renders none. A chart bump
  would run the new chart's templates against the old binary until someone
  noticed.

## Consequences

- The data slice installs, and the image scan reaches every image the render
  produces.
- A pod the cluster recreates comes back with no buckets and no objects until
  `task stack:data:enable` reruns the hook.
- The key pair lives in three values files, seaweedfs's, velero's and
  Druid's, and changing it means changing all three.
- Druid's buckets exist whether or not Druid is installed.
- The chart renders an SFTP Secret with generated passwords even though SFTP
  is off. The chart keeps the first values it generates across upgrades.
