# Container Design and Orchestration: Technical Report

**Application:** Product catalogue microservices (`productservice`, `couponservice`, MySQL)  
**Platform:** Docker Compose (baseline), Kubernetes on a local kind cluster with one control-plane node and two worker nodes (experiments)

> **Engineering question:** How effectively does the containerised deployment support repeatability, scalability, resilience and safe change, and what limitations remain?

> No numbers in this report are invented. Measurements come from my own runs. The rest describes the design that is already built, or something I actually observed while building it.

---

## 1. Problem and Architecture

### 1.1 Operational requirements

The organisation wants to know whether this deployment can cope with the things that go wrong or change in normal operation. I turned that into six requirements, each one tested by an experiment in Section 5.

| # | Requirement | How it is tested |
|---|---|---|
| R1 | The whole deployment can be destroyed and recreated from version-controlled files, with business data intact. | Experiment 1 |
| R2 | Adding capacity to the primary service should improve behaviour under load, or I should be able to say why it does not. | Experiment 2 |
| R3 | Losing one application instance must not take the service down for long, and recovery must not need a human. | Experiment 3 |
| R4 | A new version can be rolled out without an outage, and a bad version can be stopped and reverted. | Experiment 4 |
| R5 | Persistent data must not depend on the lifetime of any container or pod. | Experiment 1 |
| R6 | Configuration and secrets differ per environment and must stay outside the images. | Design review (Section 2.2) |

I treat observability (logs, events, resource metrics) as a means of explaining behaviour, not as a requirement in itself (Section 5.5).

### 1.2 Architecture

```
                       laptop (localhost:30090)
                                |
                     NodePort 30090 (only external entry)
                                |
 +------------------------- kind cluster, namespace "catalogue" -------------------------+
 |                                                                                        |
 |   Deployment: productservice  --HTTP, ClusterIP-->  Deployment: couponservice          |
 |      :9090                                             :9091                           |
 |         |                                                 |                            |
 |         +------------------- JDBC ------------------------+                            |
 |                               |                                                        |
 |                  StatefulSet: mysql (headless Service, :3306)                          |
 |                               |                                                        |
 |                       PVC data-mysql-0 (1Gi)                                           |
 +----------------------------------------------------------------------------------------+
        ConfigMap app-config (URLs, user)      Secret db-credentials (DB password)
```

| Service | Role | Exposed outside the cluster? |
|---|---|---|
| `productservice` (Spring Boot 3.1, Java 17) | Public REST API (`/productapi/products`). When a product is created it calls `couponservice` to look up the coupon and applies the discount to the price, then stores the product. | Yes, via NodePort 30090 only |
| `couponservice` (Spring Boot 3.1, Java 17) | Internal REST API for coupons (`/couponapi/coupons`). | No, ClusterIP only |
| `mysql` (MySQL 8.0) | One database (`servicedb`) shared by both services. | No, headless Service only |

Communication is synchronous: client to product over HTTP, product to coupon over HTTP (using the Service DNS name), and both services to MySQL over JDBC. This means that product creation fails if coupon or the database is unavailable, which is a coupling I measure rather than hide (Experiment 3).

### 1.3 Major design decisions and trade-offs

| # | Decision | Alternative rejected | Why | Cost I accept |
|---|---|---|---|---|
| D1 | **One MySQL instance** as a StatefulSet with a PVC. | Replicated MySQL (primary/replica, or an operator). | The assignment is about the orchestration of the application, and replication adds a second system to operate and explain. A StatefulSet still gives a stable identity and a volume that outlives the pod. | The database is a single point of failure. Its failure is outside what Experiment 3 recovers from, and I say so in Section 6.2. |
| D2 | **kind cluster with one control-plane node and two worker nodes.** | A single-node cluster, or Minikube. | The assignment says a single-node local cluster is sufficient, but a control-plane plus two workers is a more realistic topology: application pods run on the workers, the control plane runs only the Kubernetes components, and the scheduler has more than one node to place replicas on, so I can record where each pod landed. kind creates all three nodes from one small cluster file that can be version-controlled, and starts them in about a minute. | All three nodes are containers on the same laptop, so they share one CPU, one memory pool and one disk. Replicas on different nodes still compete for the same physical resources, so scaling results show scheduling and load-balancing behaviour, not real capacity growth, and the nodes are not independent failure domains. The three node containers also use more memory than a single node. |
| D3 | **Images built locally and loaded into kind** (`kind load docker-image`), no registry. | Push to a registry (Docker Hub / ECR). | Removes credentials, network dependence and a moving part. Image tags (`v1`, `v2`) still identify the version precisely. | Not how a real pipeline distributes images. `imagePullPolicy: IfNotPresent` is needed so the node does not try to pull. |
| D4 | **Version baked into the image** as `APP_VERSION`, shown at `/actuator/info`, with the **same source code** in v1 and v2. | Changing application code to print a version, or using only a manifest label. | The rollout experiment needs a version change that is visible in a client response, but the microservice code must not be modified. | v1 and v2 differ only by their version string, so this tests the update mechanism and not a behavioural change in the code. |
| D5 | **Probes and resource limits on every workload.** | Running without probes and limits. | Readiness decides whether traffic is sent to a pod, which Experiments 3 and 4 depend on. Limits make CPU measurements meaningful. | JVM start-up is slow, so probes need generous start-up allowances (see 2.1 and 5.5). |
| D6 | **Non-root containers** and no privilege escalation. | Default root user in the base image. | Least privilege at no functional cost (Section 2.5). | Required a fixed numeric UID in the image so Kubernetes can verify it. |

---

## 2. Container Design

### 2.1 Images

| | `productservice` | `couponservice` |
|---|---|---|
| Base image | `eclipse-temurin:17-jre` | `eclipse-temurin:17-jre` |
| Inside the image | Application JAR (`app.jar`), JRE | Application JAR, JRE |
| Kept outside | DB URL, DB user, DB password, coupon service URL | DB URL, DB user, DB password |
| Tags | `v1`, `v2` | `v1`, `v2` |
| Exposed port | 9090 | 9091 |

**Build process.** Each image is built from its own Dockerfile (`images/*.Dockerfile`) after the JAR is produced with Maven. Both images are built the same way, and the tag is the only thing that identifies a release. `APP_VERSION` is passed as a build argument and stored as an environment variable, so `/actuator/info` reports which image answered a request.

**What I deliberately did not do.** The base image is pinned to a major version (`17-jre`) rather than a digest, which is simple but not fully reproducible, because a later rebuild could pick up a newer patch release. I accept that for a coursework scale and list it as a limitation.

**Dockerfile design choices.**

- *Layer order.* The base image and the user creation come first, the application JAR (the part that changes on every release) is copied after them, and metadata (`ENV`, `LABEL`) comes last. A new release therefore reuses the cached lower layers. Limitation: the JAR is a Spring Boot fat JAR of about 66 MB in one layer, so every code change rewrites that whole layer. Spring Boot's layered-JAR mode would split dependencies from application code, but I kept the simple form because the lab does not rebuild often.
- *Build context.* The build is not multi-stage: Maven produces the JAR first and the Dockerfile only copies it. This keeps the image free of build tools and source. The `.dockerignore` file is an allow-list (`*` and then only the JAR), so source files and any local secrets cannot end up in the build context or the image by accident.
- *Process model.* `ENTRYPOINT` uses the exec form, so the JVM is the container's main process and receives `SIGTERM` directly when Kubernetes stops the pod. A shell-form entrypoint would put a shell in front and could swallow the signal.
- *No JVM tuning.* The image sets no heap flags. The JVM sizes its default heap from the container's memory limit (by default a quarter of it), so the Kubernetes limit of 768Mi implies a heap of roughly 190 MB. I did not tune this, and it could matter under heavy load.

### 2.2 Configuration

Nothing environment-specific is in an image. Spring Boot reads settings from environment variables, which lets the same image run in any environment.

| Setting | Compose | Kubernetes |
|---|---|---|
| DB URL, DB user, coupon URL | `environment:` / `.env` | **ConfigMap** `app-config` |
| DB password | `.env` file (not committed) | **Secret** `db-credentials` |

A detail that caused a real risk of silent failure: the coupon URL property is `couponService.url`, which Spring binds from `COUPONSERVICE_URL`. The more natural `COUPON_SERVICE_URL` would bind to `coupon.service.url` and be ignored. This is recorded as a comment in the ConfigMap.

**Trade-off.** A Kubernetes Secret is only base64-encoded, not encrypted, unless encryption at rest is configured. It is still better than baking a password into an image, because it can be changed and rotated without a rebuild and its access can be restricted. In this lab the Secret is written in a manifest with a placeholder value. In production I would create it out-of-band or use an external secret manager so the value never enters version control.

**Configuration strategy in the Dockerfile.** The rule is that the image carries what is the same in every environment, and the environment supplies what differs.

- *Baked into the image:* the application JAR, the runtime, the non-root user, and three non-sensitive settings as `ENV` (`MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE`, `MANAGEMENT_INFO_ENV_ENABLED`, and `INFO_APP_VERSION`). The first two add the `info` endpoint and switch on the environment info contributor, so that `/actuator/info` can report the version in Experiment 4 (the JAR's own configuration already exposes `health` and `prometheus`). They are a deliberate exception to "no configuration in the image" because they are not secret and the version must travel with the image, and they can still be overridden by an environment variable at runtime.
- *Build-time versus run-time.* `APP_VERSION` is a build argument (`ARG`) that is copied into `ENV` and an image label. Build arguments remain visible in the image history, so nothing sensitive is ever passed this way. Passwords and URLs are neither `ARG` nor `ENV` in the Dockerfile.
- *Defaults inside the JAR.* The JAR's own `application.yml` contains development defaults (a `localhost` database and an empty password). Spring Boot lets environment variables override them (`SPRING_DATASOURCE_URL`, `SPRING_DATASOURCE_PASSWORD`, `COUPONSERVICE_URL`), which is how Kubernetes injects the ConfigMap and Secret. If the injection is missing, the service tries `localhost`, fails to connect and does not start, so a missing setting shows up as a failed pod and not as a service silently using a development database.
- *Why not a mounted config file.* Environment variables fit this application (every setting is a single string) and need no extra volume. A mounted file would be preferable for large or structured configuration and for settings that must change without restarting the pod.

### 2.3 Networking

- Services find each other by DNS name (`couponservice`, `mysql`), so pod IPs can change freely when pods are replaced.
- Only `productservice` is published (NodePort 30090). `couponservice` is `ClusterIP` and MySQL is headless, so neither can be reached from outside the cluster.
- In Compose the same rule is applied by publishing only the product port on the host.

### 2.4 Persistent state

Business data lives in MySQL on a volume that is separate from the container.

- **Compose:** a named volume mounted at `/var/lib/mysql`.
- **Kubernetes:** a `volumeClaimTemplate` in the StatefulSet, giving PVC `data-mysql-0`. Deleting the pod, or even the StatefulSet, does not delete the PVC, so the data survives. The PVC is only removed if I delete it explicitly.

**Disposable versus persistent.** Pods, ReplicaSets, pod IPs, container filesystems and application JVM memory are disposable runtime state. The database contents on the PVC are persistent state. Experiment 1 verifies this boundary with evidence instead of assuming it.

**The writable container layer.** A running container has a thin writable layer on top of the read-only image layers (copy-on-write). It is private to that container and is discarded when the container is replaced, so nothing that matters may live there.

- *What the application writes there.* I checked a running `productservice` pod. It runs as UID 10001, and `/app` is owned by root, so the application cannot write into its own directory (a write test returned `Permission denied`). Its runtime writes go to `/tmp`: JVM performance data (`hsperfdata_app`) and Tomcat working directories. These are temporary and are recreated when the pod restarts. Logs are written to standard output, not to files, so they do not fill the layer and can be read with `kubectl logs`.
- *What must not be there.* Business data. MySQL's data directory is a mounted volume (PVC), so its writes bypass the container layer completely, which is also why the data survives pod replacement (Experiment 1).
- *What I did not do.* The root filesystem is not mounted read-only (`readOnlyRootFilesystem` is not set), because I have not tested that the JVM and Tomcat run correctly with only an in-memory `/tmp` writable. It would be a sensible hardening step, and it would make the "nothing important is written to the container layer" rule enforced instead of observed.

### 2.5 Security decisions

1. **Non-root execution.** The images create a system user with a fixed UID/GID `10001` and run as it. The pod spec sets `runAsNonRoot: true`, so Kubernetes will refuse to start the container if the image ever reverts to root. The numeric UID is required because Kubernetes cannot verify a user given by name.
2. **Least privilege.** `allowPrivilegeEscalation: false` and all Linux capabilities dropped for both application containers.
3. **Restricted exposure.** Only one port is reachable from outside the cluster (Section 2.3).
4. **Secret handling.** The database password is not in any image and not in any ConfigMap (Section 2.2).

**Known gaps.** There are no NetworkPolicies, so any pod in the cluster can reach MySQL. Both services connect to MySQL as `root`, which is convenient but broader than needed. A dedicated least-privilege database user would be the next step.

---

## 3. Docker Compose Baseline

### 3.1 Application topology and reproducibility

The Compose file (`docker-compose.yml`) describes the same three services as the Kubernetes deployment: `mysql`, `couponservice`, `productservice`, one user-defined network, and one named volume `mysql-data` mounted at `/var/lib/mysql`. Start-up ordering uses `depends_on` with health checks (MySQL must be healthy before the application containers start, and coupon must be healthy before product starts). Only `productservice` is published on the host, on port **19090**, so it does not clash with the kind NodePort 30090. Coupon is published on 19091 only so coupons can be seeded; it is not the public API. The deployment is created with `docker compose up -d --wait`, with no manual `docker run` steps.

### 3.2 Selected baseline observations

These are qualitative checks that the Compose stack is working, not a second copy of Experiments 1–4. Kubernetes is where the controlled measurements sit.

| Observation | How it is shown | Recorded value |
|---|---|---|
| Created from configuration | `docker compose up -d --wait` from `docker-compose.yml` | Stack came up from the file alone. First pull of `mysql:8.0` took about 65 s; containers reached healthy in about **22 s** after create (`compose-baseline.png`) |
| Three services present | `docker compose ps` | `mysql`, `couponservice`, `productservice`, all **healthy**; product on **19090**, coupon on **19091** |
| Availability / response | `GET /actuator/health` on 19090 | `{"status":"UP"}` |
| Service-to-service and persistence | POST with coupon, then `down` / `up -d` without `-v` | Shown in the screencast baseline slot (same file and named volume). Not repeated as a second measured table here |

![Figure C (`compose-baseline.png`): Compose stack healthy on 19090/19091](screenshots/compose-baseline.png)

**Figure C (`screenshots/compose-baseline.png`).** `docker compose up -d --wait` then `docker compose ps` and `curl localhost:19090/actuator/health`. Three services healthy; health `UP`.

### 3.3 What Compose solves and what remains

**Solves:**

- A single file describes the topology, so the setup is repeatable and reviewable.
- Service discovery by name, an isolated network, and a persistent volume.
- Start-up ordering through health-gated `depends_on`.

**Does not solve:**

- No automatic healing across failures: a container that dies is only restarted if a restart policy is set, and nothing replaces an unhealthy-but-running one.
- No rolling updates: changing an image means stopping and recreating the container, so there is a gap in service.
- Scaling is manual, and without a load balancer in front, replicas do not share traffic cleanly behind one published port.
- Everything runs on one host, so there is no scheduling and no node-level resilience.

These gaps define what Kubernetes is evaluated against.

---

## 4. Experimental Method

### 4.1 Environment and assumptions

| Item | Value |
|---|---|
| Docker | Docker Desktop, Engine 27.5.1 |
| Kubernetes | kind, **one control-plane node and two worker nodes**, Kubernetes v1.34.0 |
| Namespace | `catalogue` |
| Per-service resources | requests 100m CPU / 384Mi; limits 500m CPU / 768Mi (MySQL: 100m / 512Mi, limit 1 CPU / 1Gi) |

**Environment before the experiments.**

![Figure 0 (`exp-before-all.png`): nodes, namespaces, workloads, pods, kind node containers and NodePort 30090](screenshots/exp-before-all.png)

**Figure 0 (**`screenshots/exp-before-all.png`**).** Command: `kubectl get nodes`; `get ns`; `kn get deploy,sts,svc,pvc`; `kn get pods`; `docker ps` filtered to `kind-local-k8s`. **Correct result:** three nodes `Ready`; namespace `catalogue`; Deployments for coupon and product, StatefulSet `mysql`, Services, PVC `Bound`; three pods `1/1 Running`; control-plane publishes `0.0.0.0:30090->30090/tcp`. The `kindest/node` images in `docker ps` are the cluster nodes, not the application images. **This capture matches:** `kind-local-k8s-control-plane`, `worker` and `worker2` are `Ready` on Kubernetes v1.34.0; namespace `catalogue` is Active; `couponservice` and `productservice` are Deployments `1/1` and `mysql` is a StatefulSet `1/1`; PVC `data-mysql-0` is Bound to `pvc-e4de82a2-4af4-475d-b403-0758a4954f67`; pods `couponservice-5f46dc66c8-26v78`, `mysql-0` and `productservice-7d54d8c896-bsfqb` are `1/1 Running`; the control-plane container publishes `0.0.0.0:30090->30090/tcp`.

**Assumptions and their consequences.**

- The three nodes are Docker containers on one laptop and share its CPU, memory and disk, so pods on different nodes still compete for the same physical resources. Results show application and orchestration behaviour on local resources only, not cloud or independent-node capacity scaling.
- Other applications were running on the same Docker host. I record this because it adds noise to timing results. Where possible I repeat measurements and report the spread.
- The database is a single instance in every experiment, so any bottleneck that sits there is shared by all replicas.

### 4.2 Workload and measurement

- **Workload (Experiment 2):** a fixed batch of 1,500 `POST` requests sent with 20 concurrent transfers by a single `curl --parallel` process (connections are reused), identical for every configuration. Warm-up batches are run first and discarded until throughput stops rising, because a freshly started JVM is slow and would otherwise make the configuration measured first look worse than it is. No dedicated load-testing tool and no long soak test is used: the assignment asks for a repeatable workload and representative measurements, and every metric here is available within seconds. CPU was not sampled; request distribution was recorded instead.
- **Request:** `POST /productapi/products`, because this exercises the whole chain (product, coupon, database) rather than a trivial health endpoint.
- **Metrics:** for the batch, total elapsed time (throughput), errors, mean and 95th percentile latency from `curl`'s own timing, and the number of requests each pod served (from each pod's request counter). For failure and update experiments, millisecond timestamps and HTTP status codes from a request loop. I keep each experiment to a few metrics that each prove one claim.
- **Evidence sources:** client-side output, `kubectl get events`, `kubectl get pods -w`, and application logs.

### 4.3 Controlled variables and design for each experiment

| Experiment | Variable changed | Held constant | Metrics |
|---|---|---|---|
| 1. Repeatability | Deployment is deleted and recreated | Manifests, image tags (v1), PVC | Pod names and IPs before/after, recreation time, row count before/after |
| 2. Scaling | `productservice` replicas (1 vs 3) | Request batch (count and parallelism), warm-up, image, resource limits, DB, coupon replicas | Throughput, mean and p95 latency, errors, request distribution |
| 3. Failure and recovery | One `productservice` pod is deleted during traffic | Replicas, steady request rate, image | T0/T1/T2 timestamps, client errors, events |
| 4. Safe change | Image version v1 to v2, then a deliberately broken update | Replicas (1), `maxUnavailable: 0`, `maxSurge: 1` | `/actuator/info`, pod Ready state, events, `rollout undo` |

### 4.4 Kubernetes deployment and environment preparation

**Mechanisms chosen, and why** (the assignment asks me to justify these, not to use every resource type).

| Need | Mechanism | Reason |
|---|---|---|
| Stateless services that must be replaceable and scalable | Deployment (`productservice`, `couponservice`) | Gives replica count, self-healing and rolling updates with no per-pod identity needed. |
| Controlled rolling update | `productservice` `strategy.rollingUpdate`: `maxUnavailable: 0`, `maxSurge: 1` | Written in `manifests/31-productservice.yaml` and both Experiment 4 files, so the rule “keep the last Ready pod, allow one extra” is in the file rather than an implied 25% default. |
| Database that needs durable storage and a stable name | StatefulSet with `volumeClaimTemplates` (`mysql`) | The pod may be replaced but keeps its claim and DNS name. A plain Deployment would also work for one replica, but it does not express "this pod owns this data". |
| Stable addressing | ClusterIP Service (coupon), headless Service (mysql), NodePort Service (product, port 30090) | Internal services stay unreachable from outside, and only one entry point is published. |
| Configuration and secrets | ConfigMap `app-config`, Secret `db-credentials` | Keeps environment-specific values out of the images. |
| Traffic only to working pods | Readiness probe (all), startup and liveness probes | Readiness drives Experiments 3 and 4. Startup probes protect slow JVM and MySQL first starts. |
| Predictable resource use | Requests and limits | Stops one pod starving the node and makes the shared-CPU limit explicit. |

**Operational differences from the Compose baseline.** Compose keeps the declared containers running if they are restarted by Docker, but nothing compares actual state to desired state. In Kubernetes the controllers continuously reconcile actual state to the declared state, so a deleted pod is replaced, a failed rollout is held, and a change is a new revision that can be undone. The cost is more objects to understand and a cluster to operate.

**Environment preparation (the starting state for every experiment).**

1. Create the kind cluster from the version-controlled cluster file (one control-plane node and two worker nodes, host port 30090 mapped).
2. Load the locally built images into the cluster (`productservice` and `couponservice`, tag `v1`; the `v2` images are loaded only before Experiment 4). No registry is used.
3. Apply the namespace, ConfigMap and Secret, then the MySQL StatefulSet, and wait until it is Ready. The applications do not retry the database connection at start-up (5.5), so MySQL must be Ready first.
4. Apply the coupon and product Deployments and Services, and wait until both are Ready.
5. Seed the database with two coupons (`SAVE10`, `SAVE20`), because product creation looks up a coupon first. Record the seed commands so the step is repeatable.
6. Confirm the baseline state: 1 replica of each service, `/actuator/health` returns `UP`, `/actuator/info` reports `v1`, and a test `POST` returns HTTP 200.

Initial replica settings: `productservice` 1, `couponservice` 1, `mysql` 1. Only the product replica count is changed during experiments, and it is restored afterwards so that each experiment starts from the same state.

### 4.5 Requirements mapped to experiments

Each row restates what the assignment requires and where this report shows it. If a row cannot be filled with real evidence, I will say so in the evaluation instead of leaving it out.

| Exp | Assignment requirement | What I will do | Expected result (K8s property) | Evidence / report location |
|---|---|---|---|---|
| 1 Repeatability | Remove and recreate the deployment from version-controlled definitions | Delete Deployments, StatefulSet, Services, ConfigMap, Secret, then re-apply the same manifest files | Controllers reconcile declared manifests: all three workloads return to Ready without hand-built containers | Commands and timings, 5.1 |
| | Verify required services are recovered | Wait for all three workloads to be Ready, then run a test request | ReplicaSets / StatefulSet recreate pods; a test `POST` returns HTTP 200 once Ready | Pod status and HTTP 200, 5.1 |
| | Verify persistent business data behaves as intended | Count product rows before and after. Keep the PVC in the main run, and delete it in a separate negative-control run | PVC outlives pods: row count stays when the claim is kept, and falls to 0 when the claim is deleted | Row counts, 5.1 |
| | Distinguish disposable runtime state from persistent state | Compare pod names and IPs (change) against PVC identity and data (do not change) | Pod names and IPs change; PVC volume ID and row count do not | Before/after table, 5.1 |
| 2 Scaling | Define workload, duration and conditions | Fixed request count and parallelism, warm-up first, identical for both runs, coupons seeded, other workloads noted | Same batch both sides, so a throughput change can be attributed to replica count, not a different load | 4.2 and 5.2 |
| | Measure latency, throughput, errors, CPU or request distribution | Batch elapsed time, errors and latency from `curl`; per-pod request counts for distribution | Service load-balancing: more replicas raise throughput and cut mean latency if the app was the bottleneck; requests appear on every Ready pod; p95 may not fall on a shared laptop | Table and log extract, 5.2 |
| | Keep the comparison fair | Only `productservice` replicas change (1 vs 3). Coupon replicas, MySQL, limits, image and workload are held constant, runs repeated 3 times | Any gain is from `productservice` replica count; three repeats show whether the spread overlaps | 4.3 |
| | Decide whether replicas materially improved behaviour | Compare the two runs against the run-to-run spread, and report negative results honestly | Expect a gain smaller than 3× (shared CPU and one MySQL). If ranges overlap, say the difference is not material | Interpretation, 5.2 |
| 3 Failure and recovery | Terminate or disrupt an application pod in a controlled way, during requests | Delete one `productservice` pod by name while a loop sends one POST every 0.2 seconds | Deployment self-heals: a replacement is scheduled without a further apply | 5.3 |
| | Observe client-visible behaviour, events and replacement | Request loop output, a one-second `kubectl get pods` timeline, and `kubectl get events` | With one replica, clients see errors while the new pod is `0/1`; events show Killing, Scheduled, Started | Extracts, 5.3 |
| | Measure or estimate recovery time | T0 (delete issued), T1 (replacement scheduled/started), T2 (first successful response after the outage) | T1 soon after T0 (controller); T2 after the startup/readiness probes pass, which can be tens of seconds for a JVM | Timestamp table, 5.3 |
| | Explain what continued, what failed temporarily, and why | Count client errors, note that coupon and MySQL were unaffected, explain the effect of the readiness probe | Coupon and MySQL keep RESTARTS 0. Readiness keeps the unready pod out of the Service, so the outage is “no backend”, not a 500 from a half-started JVM | 5.3 |
| 4 Safe change | Identify the version change clearly | `/actuator/info` returns `v1` then `v2` | Rolling update with `maxSurge: 1`: a new pod starts beside the old one; client-visible version moves from v1 to v2 once the new pod is Ready | 5.4 |
| | Observe rollout status and availability during the change | `kubectl rollout status` and `kubectl get pods` while `/actuator/info` is polled | YAML `maxUnavailable: 0`: old pod stays Ready until the new one is Ready | 5.4 |
| | Record any interruption, failed rollout, or recovery | Deploy a deliberately flawed version, observe that it never becomes Ready, roll back | The surge pod stays `0/1`; the previous Ready pod stays; `rollout undo` restores the last good revision | 5.4 |
| | Explain how the platform reduces or manages risk | Point at `maxUnavailable: 0` / `maxSurge: 1` in the Deployment YAML, plus readiness and revision history | Risk is managed by not taking the last Ready replica away, not sending traffic to unready pods, and keeping a revision that undo can restore | 5.4 and 6.1 |
| H Observability | Use logs, events or metrics to explain at least one behaviour or failure | Logs and events from the start-up crash loop, the interrupted MySQL initialisation and the disk-full image pull, plus those from the experiments | Events and logs name the cause (CrashLoop, probe fail, disk full), not only that a pod restarted | 5.5 |

---

## 5. Results and Evidence

> Evidence standard: measured values and timestamps, not screenshots showing a resource exists.

### 5.1 Experiment 1: Repeatability

**Question.** Can the deployment be destroyed and recreated from version-controlled files, and does the business data behave as intended?

**Method.** Reset with `./reset.sh`, which already waits (`rollout status`) until the MySQL StatefulSet and both Deployments are Ready, seeds coupons, and checks `/actuator/info` plus one `POST`. **Gate before Figure 1-1 (this run passed it):** `kn get deploy,sts` and `kn get pods` must show coupon, product and `mysql-0` all `1/1`, and `curl localhost:30090/actuator/info` must return `v1`. `./reset.sh` printed `{"app":{"version":"v1"}}` and `POST product -> HTTP 200`, and the three pods were `1/1 Running` before the 20 inserts. Only then write 20 products and snapshot pods, version, rows and PVC. Delete Deployments, StatefulSet, Services, ConfigMap and Secret, wait until pods are gone, keep the PVC. Re-apply the same manifests in order, waiting with `rollout status` after MySQL and after each Deployment. Snapshot the same state again.

The Figure 1-1 command itself does not wait for Ready; that wait lives in `reset.sh` and in the gate above. Figures 1-3 and 1-5 do wait (`rollout status --timeout=240s`). Figure 1-2 waits for deletion (`kn wait --for=delete pod`).

**Hypothesis.** Pod names and IPs change because pods are disposable. The row count and the PVC are unchanged because the data lives on the volume, and the new `mysql-0` pod re-attaches to the same claim.

**Correct result of a valid run.** Before: three Ready pods, version `v1`, `rows` about 21 (one seed product from reset plus 20 inserts), PVC volume ID recorded. After delete: only that PVC remains, same volume ID. Recreate: the same `manifests/` files, all three workloads `successfully rolled out`, elapsed time printed. After: new pod names and IPs, same PVC ID, **same row count**, version still `v1`. Negative control: new PVC ID and `rows: 0`.

**Evidence.**

| Figure | File | What it shows | Claim it supports |
|---|---|---|---|
| 1-1 | `screenshots/exp1-1-before.png` | State before deletion: three pods with names, IPs and age, version `v1`, product row count, and the PVC with its volume ID | Baseline: what exists, and what the data looks like |
| 1-2 | `screenshots/exp1-2-deleted.png` | After deleting all runtime objects: no pods, Deployments or Services remain, but the PVC is still `Bound` to the same volume | Runtime objects are disposable, the volume is not |
| 1-3 | `screenshots/exp1-3-recreated.png` | The same manifest files applied again, rollout status of each workload, and the elapsed recreation time | The deployment is recreated from versioned files alone, and how long it takes |
| 1-4 | `screenshots/exp1-4-after.png` | State after recreation, using the same commands as Figure 1-1: new pod names, IPs and age; same PVC volume ID; same row count; version `v1` | Comparison with 1-1: disposable state changed, persistent state did not |
| 1-5 (optional) | `screenshots/exp1-5-negative-control.png` | After also deleting the PVC and recreating: row count is 0 | The data was held by the volume and nothing else |

![Figure 1-1 (`exp1-1-before.png`): before deletion](screenshots/exp1-1-before.png)

**Figure 1-1 (**`screenshots/exp1-1-before.png`**).** Command: 20× `POST /productapi/products`, then `snap; kn get pvc`. **Correct result:** `productservice`, `couponservice` and `mysql-0` all `1/1 Running` with names, IPs and AGE; `version: {"app":{"version":"v1"}}`; `rows: 21`; PVC `data-mysql-0` Bound with a `pvc-…` volume ID. **This capture matches:** `couponservice-5f46dc66c8-26v78` / `10.244.1.11`, `mysql-0` / `10.244.2.10`, `productservice-7d54d8c896-bsfqb` / `10.244.1.12`, all `1/1 Running`; `version: {"app":{"version":"v1"}}`; `rows: 21`; PVC Bound to `pvc-e4de82a2-4af4-475d-b403-0758a4954f67`. The 21 rows are the one product written by `./reset.sh` plus these 20 inserts.

![Figure 1-2 (`exp1-2-deleted.png`): runtime objects deleted, PVC kept](screenshots/exp1-2-deleted.png)

**Figure 1-2 (**`screenshots/exp1-2-deleted.png`**).** Command: `kn delete deploy,sts,svc,cm,secret --all --wait=true`; `kn wait --for=delete pod --all --timeout=90s`; `kn get all,pvc`. **Correct result:** no Deployments, Services or pods; PVC still Bound to the **same** volume ID as 1-1. **This capture matches:** both Deployments, the `mysql` StatefulSet, all three Services, ConfigMap `app-config` and Secret `db-credentials` deleted; `pod/couponservice-5f46dc66c8-26v78`, `pod/mysql-0` and `pod/productservice-7d54d8c896-bsfqb` each reported `condition met`. `kn get all,pvc` then showed only `data-mysql-0`, still Bound to `pvc-e4de82a2-4af4-475d-b403-0758a4954f67`.

![Figure 1-3 (`exp1-3-recreated.png`): recreate from manifests with elapsed time](screenshots/exp1-3-recreated.png)

**Figure 1-3 (**`screenshots/exp1-3-recreated.png`**).** Command: `apply` namespace/config/MySQL; `rollout status sts/mysql`; `apply` coupon and product; `rollout status` both Deployments; print `recreate` seconds. **Correct result:** applies from `manifests/`; MySQL Ready; both Deployments `successfully rolled out`; a finite recreate time. **This capture matches:** applies of `manifests/00-namespace.yaml`, `10-config.yaml`, `20-mysql.yaml`, then `30-couponservice.yaml` and `31-productservice.yaml`; MySQL `partitioned roll out complete`; both Deployments `successfully rolled out`; `recreate: 28s`. This step is the recreate **readiness** wait.

![Figure 1-4 (`exp1-4-after.png`): after recreation, same snapshot as 1-1](screenshots/exp1-4-after.png)

**Figure 1-4 (**`screenshots/exp1-4-after.png`**).** Command: `snap; kn get pvc` (same as 1-1). **Correct result:** new pod names and IPs, small AGE; version still `v1`; **same** PVC ID as 1-1; **same** `rows` as 1-1. **This capture matches:** `couponservice-5f46dc66c8-2hs2q` / `10.244.1.13`, `productservice-7d54d8c896-gsjgr` / `10.244.1.14`, `mysql-0` / `10.244.2.11` (name kept, IP changed from `10.244.2.10`); version `v1`; `rows: 21`; PVC still `pvc-e4de82a2-4af4-475d-b403-0758a4954f67`, now aged `5m59s`, older than the replacement pods.

![Figure 1-5 (`exp1-5-negative-control.png`): PVC deleted as well](screenshots/exp1-5-negative-control.png)

**Figure 1-5 (**`screenshots/exp1-5-negative-control.png`**).** Command: delete including `pvc`; `apply` config and MySQL; `rollout status sts/mysql`; `apply` services; `rollout status` both; `kn get pvc; echo rows`. **Correct result:** new PVC volume ID; `rows: 0` after a run that previously had a non-zero count on the old volume. **This capture matches:** `persistentvolumeclaim "data-mysql-0" deleted`, both Deployments rolled out again, new volume `pvc-ac0623e7-e7d8-41dc-81bb-1ade6a4dfdaa` (not `pvc-e4de82a2-…`), `rows: 0`.

**Measured values** (from the Experiment 1 terminal run, Figures 1-1, 1-3, 1-4 and 1-5).

| | Before (1-1) | After (1-4) |
|---|---|---|
| `productservice` pod name / IP | `productservice-7d54d8c896-bsfqb` / `10.244.1.12` | `productservice-7d54d8c896-gsjgr` / `10.244.1.14` |
| `couponservice` pod name / IP | `couponservice-5f46dc66c8-26v78` / `10.244.1.11` | `couponservice-5f46dc66c8-2hs2q` / `10.244.1.13` |
| `mysql-0` pod name / IP | `mysql-0` / `10.244.2.10` | `mysql-0` / `10.244.2.11` |
| PVC volume ID | `pvc-e4de82a2-4af4-475d-b403-0758a4954f67` | `pvc-e4de82a2-4af4-475d-b403-0758a4954f67` (same) |
| Product rows | `21` | `21` |
| Application version | `{"app":{"version":"v1"}}` | `{"app":{"version":"v1"}}` |
| Time from `apply` to all workloads Ready | n/a | **28 s** (Figure 1-3) |

Negative control (Figure 1-5), after also deleting the PVC: new claim `data-mysql-0` bound to `pvc-ac0623e7-e7d8-41dc-81bb-1ade6a4dfdaa`; `rows: 0`.

**Did this run match the intended check.**

| Intended check | Result of this run |
|---|---|
| Three Ready pods (`productservice`, `couponservice`, `mysql-0`) in the before snapshot | **Met.** Figure 1-1 shows all three `1/1 Running`, with names and IPs. |
| Version `v1` and a product row count (expected 21 after reset + 20 inserts) before deletion | **Met.** `version: {"app":{"version":"v1"}}` and `rows: 21`. |
| After delete: no Deployments/Services/pods, PVC still `Bound` to the same volume | **Met.** The three pods reported `condition met`. `kn get all,pvc` showed only `data-mysql-0`, still Bound to `pvc-e4de82a2-…`. |
| Recreate from the same manifests; all three workloads Ready | **Met.** `00-namespace` / `10-config` / `20-mysql`, then `30-couponservice` / `31-productservice`; MySQL `partitioned roll out complete`; both Deployments `successfully rolled out`; **28 s**. |
| After recreation: new pod names and IPs; same PVC; same row count; version `v1` | **Met.** Coupon and product pod names changed. `mysql-0` kept its name and changed IP (`10.244.2.10` → `10.244.2.11`). PVC ID unchanged. `rows: 21` before and after. Version still `v1`. |
| Negative control: new PVC identity, `rows: 0` | **Met.** New volume ID `pvc-ac0623e7-…`, against `rows: 21` on `pvc-e4de82a2-…`. After the delete, `rows: 0`. |

**Interpretation.** Recreating from version-controlled manifests worked: the same files brought MySQL, coupon and product back to Ready in 28 s, and `/actuator/info` then reported `v1`. Disposable identity changed. Coupon and product received new pod names and new IPs. `mysql-0` kept its StatefulSet name and received a new IP. The PVC identity did not change across delete-and-recreate (1-1 → 1-2 → 1-4), and the product row count stayed at 21. That supports both halves of R1 and R5: the deployment can be recreated from the files, and the business data survived because it lives on the volume, not in the pods.

The negative control separates those two claims. Deleting the PVC as well produced a new volume ID (`pvc-e4de82a2-…` → `pvc-ac0623e7-…`) and `rows: 0`. The same manifests, with a new empty volume, did not bring the 21 products back. The rows were on the volume.

Note for the discussion: recreation still used a required order (MySQL Ready before the application pods) because the applications do not retry the database connection at start-up (Section 5.5).

**Disposable versus persistent.** Pods and pod IPs are disposable. The PVC claim identity is not, and on this run the 21 product rows were not either. Deleting the claim removed the rows.

### 5.2 Experiment 2: Scaling

**Question.** Does running three `productservice` replicas instead of one materially improve behaviour under the same workload?

**Method.** The same fixed batch of 1,500 `POST /productapi/products` requests, 20 in parallel, is run against one replica and then against three. Each configuration is warmed up first (the warm-up results are discarded), then measured three times. Only the number of `productservice` replicas changes; the image, resource limits, `couponservice`, MySQL, batch size and parallelism are constant. Each request exercises the full path (product, coupon, database). The one-replica runs and the three-replica runs were taken on the same deployment: after the one-replica measurement I scaled in place, without another `./reset.sh`. CPU was not sampled.

**Hypothesis.** More replicas should shorten the batch and spread requests across pods. Because every replica shares one laptop's CPU and one MySQL instance, I expect the improvement to be smaller than the replica count suggests, and the long-tail latency may not improve.

**Evidence.**

| Figure | File | What it shows | Claim it supports |
|---|---|---|---|
| 2-1 | `screenshots/exp2-1-one-replica.png` | Deployment with one ready replica | The baseline configuration |
| 2-2 | `screenshots/exp2-2-run-1replica.png` | Three measured runs with one replica (elapsed time, throughput, errors, mean and p95 latency) and the per-pod request count | Results for one replica |
| 2-3 | `screenshots/exp2-3-scaled-to-3.png` | Deployment scaled to three replicas, all `1/1 Running` | The second configuration is fully ready before measuring |
| 2-4 | `screenshots/exp2-4-run-3replicas.png` | Three measured runs with three replicas and the request count served by each pod | Results for three replicas and the request distribution |

![Figure 2-1: One replica](screenshots/exp2-1-one-replica.png)

**Figure 2-1 (`screenshots/exp2-1-one-replica.png`).** `productservice` READY `1/1`. One pod, `productservice-7d54d8c896-6brvb`, `1/1 Running`, IP `10.244.1.19`, on `kind-local-k8s-worker2`.

![Figure 2-2: Measured runs with one replica](screenshots/exp2-2-run-1replica.png)

**Figure 2-2 (`screenshots/exp2-2-run-1replica.png`).** The `warm` line at the top (738 req/s) is the discarded warm-up. The three measured runs are 604, 570 and 677 req/s, all `errors=0`. `cntdiff` shows all 4,500 requests on `productservice-7d54d8c896-6brvb`.

![Figure 2-3: Scaled to three replicas, all ready](screenshots/exp2-3-scaled-to-3.png)

**Figure 2-3 (`screenshots/exp2-3-scaled-to-3.png`).** `deployment "productservice" successfully rolled out`. READY `3/3`. Three pods `1/1 Running`: `…-68mkm` / `10.244.1.20` on worker2 (new), `…-6brvb` / `10.244.1.19` on worker2 (the pod from Figure 2-1), `…-bq9vb` / `10.244.2.17` on worker (new). Two of the three landed on the same worker.

![Figure 2-4: Measured runs with three replicas and per-pod request counts](screenshots/exp2-4-run-3replicas.png)

**Figure 2-4 (`screenshots/exp2-4-run-3replicas.png`).** The `warm` line at the top (1,356 req/s) is the discarded warm-up after the scale. The three measured runs are 1,323, 1,037 and 924 req/s, all `errors=0`. `cntdiff` over those three runs: `…-6brvb` 1,710, `…-bq9vb` 1,466, `…-68mkm` 1,324. The per-run split was not recorded; the counter difference is the total of the three batches.

**Measured values** (copy from Figures 2-2 and 2-4; warm-up lines excluded).

| Replicas | Run | Batch time for 1,500 requests | Throughput (req/s) | Mean latency | p95 latency | Errors | Requests per pod |
|---|---|---|---|---|---|---|---|
| 1 | 1 | 2.48 s | 604 | 32.5 ms | 85.7 ms | 0 | 1,500 |
| 1 | 2 | 2.63 s | 570 | 33.8 ms | 57.1 ms | 0 | 1,500 |
| 1 | 3 | 2.22 s | 677 | 28.9 ms | 83.7 ms | 0 | 1,500 |
| 1 | median | 2.48 s | 604 | 32.5 ms | 83.7 ms | 0 | n/a |
| 3 | 1 | 1.13 s | 1,323 | 14.4 ms | 78.1 ms | 0 | see combined split |
| 3 | 2 | 1.45 s | 1,037 | 18.4 ms | 84.7 ms | 0 | see combined split |
| 3 | 3 | 1.62 s | 924 | 20.9 ms | 86.8 ms | 0 | see combined split |
| 3 | median | 1.45 s | 1,037 | 18.4 ms | 84.7 ms | 0 | n/a |

Combined over the three three-replica runs (4,500 requests): `…-6brvb` 1,710 (38.0%), `…-bq9vb` 1,466 (32.6%), `…-68mkm` 1,324 (29.4%). Sum is 4,500.

**Interpretation.** Three replicas did improve the batch. Median batch time fell from 2.48 s to 1.45 s, and median throughput rose from 604 req/s to 1,037 req/s, which is 1.72×. The two throughput ranges do not overlap: the one-replica runs were 570–677 req/s and the three-replica runs were 924–1,323 req/s, so the slowest three-replica run was still faster than the fastest one-replica run. Mean latency moved the same way, from a median of 32.5 ms (range 28.9–33.8 ms) to 18.4 ms (range 14.4–20.9 ms), again with no overlap. Every measured run had `errors=0`, so this is 9,000 requests with no HTTP failures. Requests reached all three pods. The split was uneven but not a single hot pod: 38.0% / 32.6% / 29.4%. That fits connection reuse across 20 connections. The pods need not be equal.

The gain is smaller than the replica count. Three replicas were not three times the throughput (that would be about 1,812 req/s). Median p95 did not improve: 83.7 ms with one replica and 84.7 ms with three, and the ranges overlap (57.1–85.7 ms against 78.1–86.8 ms). The best one-replica tail, 57.1 ms, was shorter than every three-replica tail. The three-replica runs also slowed across the three batches (1,323, then 1,037, then 924 req/s). I report that as the range. I did not isolate a cause.

A shared laptop and a single MySQL instance are a plausible reason the gain stopped short of 3× and the tail did not move. Two of the three pods were on `worker2`, so they were also sharing a node. This run did not separate machine contention from database contention, so I state that only as a hypothesis. What the numbers do support is narrower: adding `productservice` replicas improved throughput and mean latency under this workload, and it did not improve the 95th percentile.

**Method notes.** Two things I learned while validating the method are part of the design.

- *Warm-up.* A freshly started JVM is slow: in a trial, one replica climbed from about 70 requests per second to about 750 over roughly 20 consecutive batches before it stabilised. Measuring before that would attribute JVM warm-up to the replica count. An early exploratory run with a different tool and insufficient warm-up gave a misleading "three times faster" picture for exactly this reason; its numbers are not used. On this run the discarded warm-up line was 738 req/s with one replica and 1,356 req/s after the scale to three. Both lines are visible at the top of Figures 2-2 and 2-4 and are excluded from the table. An earlier sequence on the same single pod, taken before `warm`, printed 93, then 149, then 187 req/s. That sequence is not used.
- *Load generator.* A first version that started one `curl` process per request was limited by the client side (process start-up and Docker port forwarding), not by the service: raising concurrency from 1 to 20 barely changed throughput, so it could not distinguish one replica from three. The final version uses a single `curl --parallel` process with connection reuse. In trials it reached about 750 requests per second with one warmed replica and 1,000 to 1,270 with three, close to the results of a separate trial with a dedicated load tool, so the load generator was not the limit. Run-to-run variation remained large (for example 630 to 1,270 requests per second with three replicas), which is why each configuration is measured three times and the median and range are reported. Those trial figures are not this run. This run's medians are 604 req/s and 1,037 req/s, and the three-replica runs in this run span 924 to 1,323 req/s.

### 5.3 Experiment 3: Failure and recovery

**Question.** When one application pod is killed during traffic, what does a client experience, and how long until service is normal?

**Method.** With one `productservice` replica, a background request loop sends one `POST` every 0.2 seconds and records a millisecond timestamp, HTTP status and latency. After a steady period the `productservice` pod is deleted. A one-second pod status timeline and the Kubernetes events are captured, and the request log is analysed afterwards.

**Definitions.** T0 is the moment the delete command is issued. T1 is the first moment a replacement pod is visible in the pod timeline (one-second resolution). T2 is the timestamp of the first successful response after the last failed request (millisecond resolution).

**Hypothesis.** With one replica there is a window with no ready backend, so some requests fail. Its length should be set mainly by JVM start-up and the readiness probe. `couponservice` and MySQL should be unaffected.

**Evidence.**

| Figure | File | What it shows | Claim it supports |
|---|---|---|---|
| 3-1 | `screenshots/exp3-1-before.png` | One ready pod, version `v1`, and the request log showing steady `200` responses with latency | Healthy state before the fault |
| 3-2 | `screenshots/exp3-2-kill-timeline.png` | T0, the deleted pod name, and a one-second timeline of pod states until the replacement is `1/1 Running` | T0 and T1, and how the replacement progressed |
| 3-3 | `screenshots/exp3-3-client-errors.png` | Request counts per status code, first and last failed request, and the first `200` after the outage | Client-visible errors and T2 |
| 3-4 | `screenshots/exp3-4-after-and-events.png` | `couponservice` and `mysql-0` with zero restarts, the new `productservice` pod name, and Kubernetes events | What kept working, and the platform's own record of the recovery |

![Figure 3-1: Before the fault](screenshots/exp3-1-before.png)

**Figure 3-1 (`screenshots/exp3-1-before.png`).** One `productservice` pod, `productservice-7d54d8c896-666jq`, `1/1 Running`, IP `10.244.2.20`, on worker. `couponservice-5f46dc66c8-2l89r` and `mysql-0` are also `1/1` with 0 restarts. `version: {"app":{"version":"v1"}}`. The last five loop lines are all `200`, about 0.24 s apart.

![Figure 3-2: Pod deletion and replacement timeline](screenshots/exp3-2-kill-timeline.png)

**Figure 3-2 (`screenshots/exp3-2-kill-timeline.png`).** T0 is `18:11:06.042`, deleting `productservice-7d54d8c896-666jq`. At `18:11:06.106` that pod is `1/1 Terminating` and `productservice-7d54d8c896-8c669` is already `0/1 Pending`. That is T1. The new pod is `ContainerCreating` at `18:11:07.177` and `0/1 Running` from `18:11:08.241`. The first `1/1 Running` line is `18:11:53.074`.

![Figure 3-3: Client-side results during the interval](screenshots/exp3-3-client-errors.png)

**Figure 3-3 (`screenshots/exp3-3-client-errors.png`).** 542 loop lines: 490 with status `200` and 52 with status `000`. The first `000` is `18:11:06.310` (0.003 s). The last `000` is `18:11:52.323` (2.003 s, the curl timeout). The first `200` after that outage is `18:11:54.551`. There is no `200` between the first and the last `000`, so the failure block is contiguous.

![Figure 3-4: State after recovery and Kubernetes events](screenshots/exp3-4-after-and-events.png)

**Figure 3-4 (`screenshots/exp3-4-after-and-events.png`).** `couponservice-5f46dc66c8-2l89r` is still the same pod, RESTARTS 0, AGE `8m39s`, IP `10.244.2.19`. `mysql-0` is RESTARTS 0, AGE `9m4s`, IP `10.244.1.22`. Both ages continued from Figure 3-1 (`4m59s` and `5m24s`); they were not recreated. The product pod is the new name `productservice-7d54d8c896-8c669`, `1/1`, IP `10.244.1.23` on worker2, AGE `2m41s`. Version is still `v1`. Events for the replacement include `Killing` on `…-666jq`, then `Scheduled`, `Created` and `Started` on `…-8c669`. Later events on the new pod are `Startup probe failed` (`connection refused`, then `context deadline exceeded`).

**Measured values** (from Figures 3-2, 3-3 and 3-4).

| Event / measure | Value |
|---|---|
| Pod terminated (T0) | `18:11:06.042`, pod `productservice-7d54d8c896-666jq` |
| Replacement began (T1) | `18:11:06.106`, pod `productservice-7d54d8c896-8c669` `0/1 Pending` |
| Replacement first `1/1 Running` | `18:11:53.074` (47.0 s after T0) |
| Service back to normal (T2) | `18:11:54.551` |
| Recovery time (T2 minus T0) | **48.5 s** |
| Requests sent during the observation | 542 |
| Failed requests (non-200) | 52 (`000`), 9.6% |
| Successful requests | 490 (`200`) |
| First and last failed request | `18:11:06.310` / `18:11:52.323` |
| `couponservice` / `mysql-0` restarts | 0 / 0 |

**Interpretation.** With one replica, deleting the only `productservice` pod did take the client down, and the platform replaced the pod without a further command. The replacement object existed 64 ms after T0. The container was `Running` about 2 s after T0, but it stayed `0/1` until `18:11:53.074`. Events show the startup probe could not connect, then timed out, which is the JVM not listening yet. For that whole window the Service had no ready endpoint. The client did not receive HTTP errors from the application. It received curl status `000`: the first failures returned in a few milliseconds (nothing accepted the connection), and the last one ran into the 2 s curl limit. The first `200` after the outage is 1.5 s after the new pod became `1/1`, and 48.5 s after T0. The 0.2 s loop did not miss the gap. 52 of 542 requests failed.

`couponservice` and `mysql-0` kept the same names, IPs and zero restarts, and their ages kept increasing. Version stayed `v1`, because the replacement used the same image. The failure was confined to the deleted product pod and to the requests that arrived before its replacement was ready. The length of the outage is the new JVM's start-up, not the time Kubernetes took to notice the deletion.

### 5.4 Experiment 4: Safe change

**Question.** Can a new version be rolled out without taking the last Ready pod away, and is a faulty version held off the Service and reverted?

**Method.** `productservice` is one replica, with `maxUnavailable: 0` and `maxSurge: 1` in the Deployment YAML (`manifests/31-productservice.yaml`, `experiments/productservice-v2.yaml`, `experiments/productservice-broken.yaml`). Two applies, then undo. Evidence is `/actuator/info`, `kubectl get pods`, `rollout status`, and events. I do not treat a request-loop time series as the proof; the report numbers from that loop are only a check that clients were not taken down.

1. Apply `productservice-v2.yaml`. Wait until `rollout status` succeeds. Expect a new pod beside the old one, then info `v1` → `v2`, old pod Terminating.
2. Apply `productservice-broken.yaml` (same v2 image, `jdbc:mysql://no-such-db:3306/servicedb`). Do not wait for Ready. Expect the surge pod `0/1`, the previous pod still `1/1`, events `Startup probe failed`.
3. `kubectl rollout undo`. Expect the bad pod gone and info still `v2`.

**Result.**

| Step | What I checked | What I saw |
|---|---|---|
| Before | Strategy fields, `/actuator/info`, one Ready pod | `replicas=1 maxUnavailable=0 maxSurge=1`; version **v1** |
| Good update | `rollout status`, pods, `/actuator/info` | New pod `1/1`, old pod leaving (`0/1` / Error while terminating), version **v2** |
| Bad update | pods, info, events | Surge pod **`0/1`** (`CrashLoopBackOff` / probe fail); good v2 still **`1/1`**; version still **v2**; `Startup probe failed` |
| Undo | `rollout undo`, pods, info, history | Bad pod removed; same Ready v2 pod kept. History revisions 1, 3, 4 (revision 2 reused by undo) |

An earlier instrumented good update (request loop) recorded 2 curl `000` in 1,940 POSTs at cutover. That supports “not zero downtime”; the figures below are the strategy and readiness proof without replaying that loop.

![Figure 4-1: Before — strategy 0/1 and version v1](screenshots/exp4-1-before.png)

![Figure 4-2: Good rollout — v2 Ready](screenshots/exp4-2-v2-rollout.png)

![Figure 4-4: Bad surge pod held off Ready; previous v2 still serving](screenshots/exp4-4-broken-held.png)

![Figure 4-5: Undo leaves the good v2 pod](screenshots/exp4-5-rollback.png)

**Interpretation.** `maxSurge: 1` starts the new pod beside the old one. `maxUnavailable: 0` keeps the last Ready pod until the new one is Ready, which is why `/actuator/info` moved from v1 to v2 without a long gap. Readiness kept the broken database URL off the Service. Undo restored the last good revision without starting another JVM. v1 and v2 differ only by the version string, so this tests the update mechanism, not a behaviour change. A short cutover can still produce a few `000` responses; this is not a claim of zero downtime.

### 5.5 Observability evidence

These three failures showed up while I was building the deployment. The cluster has since been reset, so I do not have a log paste from that session. The behaviour is what I recorded at the time.

1. **Pods crash-looping at start-up.** When I deployed the application pods before MySQL was ready, both services went into `CrashLoopBackOff`. The logs showed Hibernate failing to obtain a JDBC connection, then the process exiting. This shows that the applications do not retry the database connection at start-up, and that Kubernetes restart back-off compensates for it. It is a real coupling risk. In the final procedure I start MySQL first and wait for it to be Ready.
2. **MySQL data directory corrupted by an interrupted first start.** A MySQL pod was restarted during its first initialisation and then failed with `--initialize specified but the data directory has files in it`. I fixed this by adding a `startupProbe` so the liveness probe cannot kill the container while it initialises, and by recreating the volume.
3. **Node disk exhaustion.** The first MySQL image pull failed with `no space left on device` (events: `ErrImagePull`), because the Docker VM disk was full. Events, not application logs, pointed to the cause.

---

## 6. Engineering Evaluation

> Answer the central question, one short paragraph per theme, each tied to measured evidence. Experiments 1 to 4 below use the measurements in Section 5.

### 6.1 Strengths

- **Repeatability.** The whole environment, apart from the database contents, is defined by a handful of manifests. Experiment 1 recreated MySQL and both services from those files in **28 s**, all three workloads Ready, version `v1`. Pod names and IPs changed (`mysql-0` kept its name and moved from `10.244.2.10` to `10.244.2.11`). The PVC volume ID stayed `pvc-e4de82a2-4af4-475d-b403-0758a4954f67`, and the product row count stayed **21**. Deleting that PVC as well produced a new volume (`pvc-ac0623e7-e7d8-41dc-81bb-1ade6a4dfdaa`) and `rows: 0`, so the rows were on the volume.
- **Scalability.** Under the same 1,500-request batch, three `productservice` replicas raised median throughput from 604 req/s to 1,037 req/s (1.72×) and cut median batch time from 2.48 s to 1.45 s. The ranges do not overlap, and all three pods received traffic (1,710 / 1,466 / 1,324 of 4,500 requests). The gain is well short of 3×, and median p95 stayed about 84 ms. Extra replicas helped throughput and mean latency. They did not help the tail.
- **Resilience.** With one `productservice` replica, deleting that pod during a request loop produced a replacement without another command. The new pod existed 64 ms after the delete (T0 `18:11:06.042`, T1 `18:11:06.106`) and was `1/1` at `18:11:53.074`. The client was not spared: 52 of 542 requests returned curl `000`, and the first `200` after the outage was at `18:11:54.551`, **48.5 s** after T0. `couponservice` and `mysql-0` kept zero restarts. The outage matches the new JVM's start-up, which the startup probe recorded as connection refused and then a timeout, so the Service had no ready pod until that passed.
- **Safe change.** The Deployment states `maxUnavailable: 0` and `maxSurge: 1`. A good update showed `/actuator/info` v1 then v2, with the old pod removed only after the new one was `1/1`. A bad update stayed `0/1` (`Startup probe failed`) while the previous v2 pod kept serving. `rollout undo` left that same Ready pod in place. A request sample during the good cutover had 2 curl `000` in 1,940 POSTs; that is not zero downtime.
- **Security baseline.** Non-root, least privilege, minimal exposure, secrets outside the images.

### 6.2 Limitations

- **Single database instance.** Not replicated and not backed up. If MySQL or its volume is lost, the system has no data and no automatic recovery. Experiment 1 showed that directly: deleting the PVC dropped the row count from 21 to 0. Experiment 2's throughput gain stopped at 1.72× rather than 3×, which is consistent with a shared limit, but that run did not show the database was the limit.
- **All nodes on one laptop.** The cluster has three nodes, but they are containers sharing one machine's CPU, memory and disk, so there is no independent node failure domain and extra replicas still compete for the same physical resources. No node-failure experiment was run.
- **Coupled services.** Product depends synchronously on coupon, and the applications do not retry the database connection at start-up (5.5).
- **Security gaps.** Applications connect as the database root user, no NetworkPolicy, Secret not encrypted at rest, images pinned by tag rather than digest.
- **Measurement noise.** Other workloads shared the machine.

### 6.3 Trade-offs

| Dimension | Docker Compose | Kubernetes (kind) |
|---|---|---|
| Complexity | One file, quick to understand | Many resource types, more to learn and debug |
| Portability | Runs anywhere Docker runs | Same manifests move to a real cluster, but storage and ingress details differ |
| Resilience | Manual recovery, no self-healing | Self-healing, readiness gating |
| Safe change | Recreate containers, a gap in service | RollingUpdate with `maxUnavailable: 0` / `maxSurge: 1`, history and rollback |
| Operational effort | Low | Higher: cluster, image loading, probes to tune |
| Cost | Lowest | More memory and setup time, even locally |
| Security | Simple, fewer controls | More controls available (securityContext, Secrets, NetworkPolicy), but they must be configured |

For a small app on one machine, Compose is enough for the topology. Experiment 2 did measure a throughput gain from one replica to three, about 1.72× rather than 3×, with no improvement in tail latency. Scale on this laptop is a limited gain. Experiment 3 did measure self-healing: the deleted pod was replaced with no further command, but with one replica the client still lost 48.5 s of successful responses. Experiment 4 did measure a safe rollout: the bad pod never became Ready, and undo left the working v2 pod in place. The good rollout was not invisible to clients. Two of 1,940 requests failed at the cutover.

---

## 7. Production Recommendation

**Recommendation (provisional): protect the data first by adding automated database backups, then move towards a replicated or managed database.**

Reasoning: Experiment 1 shows that the business data lives on one PVC. Keeping that claim preserved 21 product rows across a full recreate. Deleting it produced a new volume and `rows: 0`. There is no backup and no second database. Experiment 3 shows the other half of that split. Kubernetes replaced the deleted `productservice` pod by itself, and coupon and MySQL were untouched, but the client still saw 48.5 s without a successful response because only one product pod was running. Self-healing of the application pod does not protect the data, and with one replica it does not hide the failure. Experiment 2 does not change the priority either. Three `productservice` replicas did improve throughput, from a median of 604 req/s to 1,037 req/s, so stateless replicas are not useless. They did not reach 3×, and p95 did not improve. I do not treat MySQL as a measured throughput ceiling, because this run did not isolate it from the shared laptop. Experiment 4 does not change that order. A bad `productservice` pod was kept off the Service and removed with `rollout undo`, and the good update cost only two failed requests, but neither result protects the single PVC. The data-loss result is enough on its own to put backups, and then a replicated database, ahead of adding more application replicas.

Alternatives considered and why they rank lower for now: autoscaling the application (Experiment 2 already added replicas by hand; more of them would not restore a deleted volume), and a monitoring stack (useful but the logs and events already explained the behaviours I observed while building the deployment).

---

## References

- Kubernetes documentation: Deployments, StatefulSets, Probes, Secrets, Resource Management, Rolling Updates. https://kubernetes.io/docs/
- kind documentation: loading images and port mappings. https://kind.sigs.k8s.io/
- Docker Compose specification. https://docs.docker.com/compose/
- Spring Boot reference: externalised configuration, Actuator (`/actuator/health`, `/actuator/info`). https://docs.spring.io/spring-boot/
- Hands-on Lab: Portable K8S Lab (kind cluster configuration adapted, monitoring and Kafka parts not used). https://github.com/Rurutia1027/Hands-on-Lab.Portable-K8S-Lab
- Source application: the supplied Product-Coupon microservices (not modified).

## Declaration of AI Assistance

I designed the experiments and the container-design trade-offs. I started the local kind cluster, checked that the environment was ready, and collected every measurement in this report. The logs and screenshots are from those runs.

Against the assignment requirements, I compared what a day-to-day production environment would need and cut the deployment and the trade-off discussion down to the functions that matter for this brief. I also removed redundant tool-installation instructions, from the experiment notes and from this report, where they did not help the main points.

A generative AI assistant helped me troubleshoot when something failed, refine the wording of this report, and check that the report covers the CA2 requirements. The shell helpers I used to run the experiments (`kn`, `snap`, `bench`, `warm`, and the related functions) were drafted with that assistance. I reviewed them and ran them myself.
