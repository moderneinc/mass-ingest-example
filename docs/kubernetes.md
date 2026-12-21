# Running on Kubernetes

[`k8s/job.yaml`](../k8s/job.yaml) runs one ingest as an [indexed Job](https://kubernetes.io/docs/concepts/workloads/controllers/job/#completion-mode). Kubernetes creates a pod for each index from 0 to `SHARDS - 1` and sets `JOB_COMPLETION_INDEX` in each one. Shards count from 1, so every pod adds one to its index and runs:

```
mod publish /var/moderne/ws --sync-csv --shard $((JOB_COMPLETION_INDEX + 1))/SHARDS
```

`CONCURRENCY` caps how many of those pods run at the same time. When one finishes, Kubernetes starts the next index, until every shard has run. 

**Note:** You'll need Kubernetes 1.29 or later. This is because the manifest relies on per-index retries, which older versions don't support.

## Setting up the namespace

The namespace enforces the restricted pod security standard. The image already meets it, since it runs as an unprivileged user.

```bash
kubectl apply -f k8s/namespace.yaml -f k8s/serviceaccount.yaml
```

The Job reads its configuration from two secrets: `mass-ingest-store` and `mass-ingest-moderne`. Every key in them becomes an environment variable in the container. This keeps the manifest the same no matter which artifact store you publish to or how you connect to Moderne.

If you're publishing to S3, create the store secret with:

```bash
kubectl -n mass-ingest create secret generic mass-ingest-store \
  --from-literal=MOD_LSTS_ARTIFACTS_S3_URL=s3://your-bucket
```

[Artifact stores](stores.md) lists what goes in the secret for S3, Google Cloud Storage, Azure Blob Storage, Artifactory, Nexus and other Maven repositories.

Put where Moderne is and an access token in `mass-ingest-moderne`. If you're a SaaS customer, that's your tenant's URL and a token from your tenant:

```bash
kubectl -n mass-ingest create secret generic mass-ingest-moderne \
  --from-literal=MOD_TENANT_HOST=https://<tenant>.moderne.io \
  --from-literal=MOD_TENANT_AUTHORIZATION=<token>
```

If you're a DX customer, it's your DX's URL, such as `https://<name>.moderne.direct`, and a token you created in DX. The pods have to be able to reach DX from the cluster.

If any of your repositories are private, you'll need one more secret that holds your `.git-credentials` file. The Job mounts it read-only at `/home/moderne/.git-credentials`:

```bash
kubectl -n mass-ingest create secret generic mass-ingest-git \
  --from-file=credentials=.git-credentials
```

The Moderne and git secrets are both optional. If you're just trying mass ingest out on public repositories, the store secret is all you need.

## Starting a run

Fill in the manifest's variables and create the Job:

```bash
RUN_NAME=ingest-$(date -u +%Y%m%d-%H%M) IMAGE=registry.example.com/mass-ingest \
  SHARDS=32 CONCURRENCY=8 \
  envsubst '$RUN_NAME $IMAGE $SHARDS $CONCURRENCY' \
  < k8s/job.yaml | kubectl create -f -
```

The quoted `'$RUN_NAME $IMAGE $SHARDS $CONCURRENCY'` argument tells `envsubst` to replace only those four placeholders and nothing else. The pod's shell works out `$((JOB_COMPLETION_INDEX + 1))` when it starts, from the index Kubernetes gives it. If you only want to ingest a single organization from `repos.csv`, add `--organization "<name>"` to the command in the container's `args` before creating the Job.

To keep your LSTs current, create a Job like this every night from CI or a CronJob.

## When things fail

Most failures in a mass ingest are individual repositories that don't build. These don't fail the Job. The CLI leaves that repository's row of `repos-lock.csv` as it was and moves on, so a repository that has never built has an empty row. Once it has worked through its shard, it exits successfully.

When a pod itself fails, Kubernetes retries its index up to two more times, for three attempts in total. The retry skips what the earlier attempt already recorded (following the [rule in the README](../README.md#skipping-unchanged-repositories)), so it mostly repeats the build that was in progress. A pod lost to a reclaimed spot instance or a drained node doesn't count against those retries. A stopping pod gets two minutes after `SIGTERM` for the CLI to write the lock.

If a Job ends as `Failed` with most of its indexes complete, some index ran out of retries. Everything the other indexes built is already recorded in `repos-lock.csv`, so the next run only has to redo the repositories the failed index didn't get to.

## Watching a run

```bash
kubectl get job,pods -n mass-ingest
kubectl logs -n mass-ingest job/<run> --tail=50
kubectl get job -n mass-ingest <run> -o jsonpath='{.status.completedIndexes} / {.status.failedIndexes}'
kubectl exec -n mass-ingest -it <pod> -- bash
```

The pod logs show each repository's progress and the first error of a build that failed. The full record of why a build failed is in the `trace.csv` files the CLI writes for every command. With the `mass-ingest-moderne` secret in place, each pod sends its traces before it stops. If you're a SaaS customer, they go to your tenant, where Moderne can read them. If you're a DX customer, they go to your DX, which keeps them [where it stores telemetry](https://docs.moderne.io/administrator-documentation/moderne-dx/how-to-guides/configure-telemetry-dx). Without the secret, the traces stay on the pod's disk and are gone with the pod, so read them during the run with `kubectl exec`, under `/var/moderne/ws/.moderne/build/`.

If you want to know what a past run did, look at the `repos-lock.csv` file instead. The CLI writes it next to your `repos.csv` in the artifact store, updating it every few minutes while a shard runs and again when the shard finishes. Every repository gets a row that records where its LST was published, the commit it was built from, the CLI version, and whether the build was reproducible. A failed build leaves its row as it was, so a repository that has never built has no publish location. If you're a SaaS customer, you can also see your tenant's record of every clone, build, and publish.

If a build hangs, a shell in the running pod is the quickest way in. `mod doctor /var/moderne/ws --sync-csv` works there too.

## Sizing

There are two parts to sizing a run: how the work is split across pods, and how much CPU, memory, and disk each pod gets.

To configure how work is split across pods, you'll need to specify the `SHARDS` and `CONCURRENCY` variables when you start a run.

Set `CONCURRENCY` to the number of pods you want running at once. Since each pod builds one repository at a time, it's also how many builds run in parallel. That's the main thing that drives what a run costs.

Set `SHARDS` to the number of pieces you want the repository list split into. More shards mean each pod runs for less time, and a pod that dies has less to redo. A good rule of thumb is about four shards per concurrent pod - which keeps each pod to a few hours. You can change both numbers between runs, because the lock tracks each repository rather than the shard it ran in.

Each pod requests 3.5 CPUs, 12 GiB of memory, and 150 GiB of ephemeral storage. That fits a 4 vCPU, 16 GiB node. Keep the memory limit equal to the request. The CLI holds each build below the container's memory limit, so a build that runs out of memory fails that one repository instead of getting the pod killed. It can only do that when there is a limit to hold it under. The one side effect is that `mod doctor` in a pod warns that memory is below 16 GiB. That warning is expected.

Your largest repository decides how much disk you need. If nothing you build comes close to 150 GiB, lower the storage request. A Job still running after 18 hours is stopped by `activeDeadlineSeconds`, which puts a bound on the cost of builds that hang.

Plan for a full rebuild after every CLI release, since a lock row is only skipped when the same CLI version produced it. [Pinning the CLI version](image.md#the-cli-version) lets you choose when that happens.

## Amazon EKS

[`k8s/eks/`](../k8s/eks) is an [EKS Auto Mode](https://docs.aws.amazon.com/eks/latest/userguide/automode.html) node pool shaped for this workload. It adds one 4 vCPU spot instance per index, general purpose or memory optimized depending on price, and scales to zero when the run ends. Spot capacity is a good fit here, because a reclaimed instance only costs the progress its index hadn't yet recorded. Burstable instance types are left out, since a two-hour build would run through its CPU credits.

Tag your cluster's private subnets with `karpenter.sh/discovery=<cluster>`, then create the node class and pool:

```bash
CLUSTER_NAME=<cluster> NODE_ROLE=<cluster node role name> \
  envsubst '$CLUSTER_NAME $NODE_ROLE' < k8s/eks/nodeclass.yaml | kubectl apply -f -
kubectl apply -f k8s/eks/nodepool.yaml
```

Then uncomment the `nodeSelector` in [`k8s/job.yaml`](../k8s/job.yaml) so the Job's pods land on that pool. Rather than putting AWS keys in the store secret, give the `mass-ingest` service account an IAM role through [Pod Identity](stores.md#s3).

## Google Kubernetes Engine (GKE)

[`k8s/gke/`](../k8s/gke) adapts the same indexed Job for GKE Standard. The Google-specific pieces are the Spot node pool, scheduling patch, and Workload Identity Federation for keyless GCS access. The shared namespace, service account, ingest command, sharding, and retry settings stay in `k8s/`.

For an existing GKE Standard cluster, the [node pool script](../k8s/gke/create-nodepool.sh) and [Job patch](../k8s/gke/job-patch.yaml) adapt the shared manifests. Follow the namespace and secret setup in [Setting up the namespace](#setting-up-the-namespace), use [Workload Identity Federation](https://cloud.google.com/kubernetes-engine/docs/how-to/workload-identity) for the Kubernetes service account, and configure the store for [Google Cloud Storage](stores.md#google-cloud-storage).

The cluster must already have Workload Identity Federation enabled, and its Kubernetes service account must have access to the bucket. Set `MAX_NODES` to cap the pool and `NODE_SERVICE_ACCOUNT` to use a dedicated node identity. The default cap is eight nodes across all zones. The node identity needs Kubernetes Engine Default Node Service Account (`roles/container.defaultNodeServiceAccount`) in the cluster project and Artifact Registry Reader on the image repository.

```bash
PROJECT_ID=<project> CLUSTER_NAME=<cluster> LOCATION=europe-west1 \
  bash k8s/gke/create-nodepool.sh
```

Then apply the [Job patch](../k8s/gke/job-patch.yaml) locally so the Job's pods land on that pool:

```bash
kubectl patch --local --type=merge -f k8s/job.yaml \
  --patch-file=k8s/gke/job-patch.yaml -o yaml > /tmp/mass-ingest-gke-job.yaml
```

Follow [Starting a run](#starting-a-run), using `/tmp/mass-ingest-gke-job.yaml` instead of `k8s/job.yaml` and your image's registry path for `IMAGE`. Upload `repos.csv` to the bucket before starting the Job. The script enables the GKE metadata server on its new node pool. The patch selects the Spot pool, tolerates its taint, and replaces the EKS disruption annotation with GKE's autoscaler protection annotation.

## Azure Kubernetes Service (AKS)

[`k8s/aks/`](../k8s/aks) adapts the same indexed Job for AKS. The Azure-specific pieces are the Spot node pool, the scheduling patch, and [Microsoft Entra Workload ID](https://learn.microsoft.com/en-us/azure/aks/workload-identity-overview) for keyless Blob Storage access. The shared namespace, service account, ingest command, sharding, and retry settings stay in `k8s/`.

Your cluster needs its OIDC issuer and workload identity turned on, and permission to pull from the registry that holds your image. For an existing cluster and an Azure Container Registry:

```bash
az aks update --resource-group <group> --name <cluster> \
  --enable-oidc-issuer --enable-workload-identity --attach-acr <registry>
```

Create the [node pool](../k8s/aks/create-nodepool.sh). Set `MAX_NODES` to cap it (the default is eight nodes) and `VM_SIZE` to use something other than `Standard_D4s_v5`. Azure gives Spot instances their own vCPU quota, and each node needs four. If you don't have that quota, or don't want builds interrupted, set `PRIORITY=Regular`.

```bash
RESOURCE_GROUP=<group> CLUSTER_NAME=<cluster> bash k8s/aks/create-nodepool.sh
```

Follow [Setting up the namespace](#setting-up-the-namespace), with this as the store secret:

```bash
kubectl -n mass-ingest create secret generic mass-ingest-store \
  --from-literal=MOD_LSTS_ARTIFACTS_AZUREBLOB_URL=https://<account>.blob.core.windows.net/<container>
```

Then let the `mass-ingest` service account act as a managed identity that has access to the container. [Artifact stores](stores.md#azure-blob-storage) has the commands.

Upload `repos.csv` to the container, then start a run with the [Job patch](../k8s/aks/job-patch.yaml) applied, so the Job's pods land on that pool and receive the identity:

```bash
kubectl patch --local --type=strategic -f k8s/job.yaml \
  --patch-file=k8s/aks/job-patch.yaml -o yaml |
  RUN_NAME=ingest-$(date -u +%Y%m%d-%H%M) IMAGE=<registry>.azurecr.io/mass-ingest \
  SHARDS=32 CONCURRENCY=8 \
  envsubst '$RUN_NAME $IMAGE $SHARDS $CONCURRENCY' | kubectl create -f -
```

[Starting a run](#starting-a-run) explains the variables. The patch requests 3 CPUs instead of 3.5, because AKS and its system pods use more than half a CPU of each node. If you add your own DaemonSets, such as a monitoring agent, make sure a pod still fits. The patch also replaces the EKS disruption annotation with the cluster autoscaler's, which keeps the autoscaler from removing a node while its build runs.
