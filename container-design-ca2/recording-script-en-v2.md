# Recording script v2 (cue sheet)

Limit: 12 minutes. Camera on. **Mention** each topic in one or two sentences, then run the commands. Do not read `reset.sh`, the function table, or the report.

Cluster is already running on Docker (1 control-plane + 2 workers). Do not install Prometheus, Grafana, Helm, or a dashboard. Do not recreate kind. Do not delete Kubernetes objects for Experiment 1 on camera. If a live command prints something else, speak the **report numbers**.

**Mention (glance, do not read aloud as a script):**

| Time | Mention |
|---|---|
| 0:00 | Product + coupon + MySQL. Question: recreate, scale, recover, change safely — what still breaks. kind already up: 1 control-plane, 2 workers, on Docker. No extra UI. NodePort 30090 only. Config/Secret out of the image; data on a PVC. `reset.sh` rebuilds the namespace off camera; helpers (`kn`, `bench`, `loop`) keep the same workload. |
| 1:15 | **Baseline, not an experiment.** Compose, same three services, port **19090**. File → running. Compose gives topology and a volume; it does not heal, roll, or load-balance. |
| 2:15 | **Experiment 1 Repeatability (Kubernetes).** Delete runtime objects, keep the PVC, re-apply manifests. Report: Ready in 28 s, rows 21, PVC ID unchanged, pod names/IPs changed. Delete the PVC as well → rows 0. Do not delete on camera. |
| 3:00 | Experiment 2: same 1,500 POSTs, 1 replica vs 3. Report: 604 → 1,037 req/s, 1.72×, p95 unchanged. |
| 5:00 | Experiment 3: delete the product pod during traffic. Replacement is fast; client is down until Ready. Report: 64 ms / 48.5 s / 52×000. |
| 7:00 | Experiment 4: YAML `maxUnavailable: 0`, `maxSurge: 1`. Good v2 beside v1, then broken URL held at 0/1, then undo. Report: 2 failures on the good roll. |
| 9:00 | Limit: one MySQL, one PVC, nodes are containers on one laptop. Next: backup, not more replicas. |

Clock: baseline first, then Experiments **1–4**. Compose is not Experiment 1. Official 1:30–3:00 is “show Compose working”; we use ~1 minute of that, then Experiment 1.

| # | Time | What | On camera |
|---|---|---|---|
| 1 | 0:00–1:15 | Background, architecture, cluster already up | Diagram; `get nodes` / pods. Point at `reset.sh` / helpers; do not walk the code |
| 2 | 1:15–2:15 | **Compose baseline** (requirement B) | `compose ps`; POST + GET on **19090**; rows after `down`/`up -d` without `-v` |
| 3 | 2:15–3:00 | **Experiment 1 Repeatability** | Commands 1-1 → 1-4 below (keep PVC). Skip 1-5 on camera |
| 4 | 3:00–5:00 | **Experiment 2 Scaling** | 1 vs 3 replicas, same batch |
| 5 | 5:00–7:00 | **Experiment 3 Failure** | Delete product pod during `loop` |
| 6 | 7:00–9:00 | **Experiment 4 Safe change** | v1→v2, broken, `undo` |
| 7 | 9:00–12:00 | Evaluation | What Kubernetes solved, what remains |

---

## `reset.sh` (off camera)

Wipes namespace `catalogue` (including the PVC). Does **not** delete the kind cluster.

1. `kubectl delete namespace catalogue`
2. `kind load` `couponservice:v1` and `productservice:v1`
3. Apply `manifests/00-namespace.yaml`, `10-config.yaml`, `20-mysql.yaml`; wait MySQL Ready
4. Apply `30-couponservice.yaml`, `31-productservice.yaml`; wait both Deployments Ready
5. Port-forward coupon; POST `SAVE10` and `SAVE20`
6. Check `/actuator/info` and one product POST

After reset: version `v1`, rows = 1. Do not run it on camera (it destroys Experiment 1’s 21 rows). Do not run it between the 1-replica and 3-replica benches.

---

## Shell functions (already sourced)

| Function | What | Used in |
|---|---|---|
| `kn` | `kubectl` + context + namespace `catalogue` | all |
| `kk` | `kubectl` + context, no namespace | apply files |
| `now` | millisecond clock | exp 3 |
| `rows` | `COUNT(*)` on `servicedb.product` | exp 1 |
| `snap` | pods + version + rows | exp 1 |
| `cnt` | per-pod POST counters | exp 2 |
| `loop` | POST every 0.2 s | exp 3, 4 |
| `burst` | 20-way parallel POSTs | exp 2 |
| `summ` | errors, mean, p95 | exp 2 |
| `bench` | elapsed + throughput + `summ` | exp 2 |
| `warm` | 25 discarded batches + one printed | **off camera** |
| `cntdiff` | requests per pod in a batch | exp 2 |
| `verloop` | poll `/actuator/info` | exp 4 |

---

## Experiments 1–4 — Kubernetes feature and numbers (report)

| Exp | Kubernetes mechanism | Case | Expected if the mechanism works | Measured (report) |
|---|---|---|---|---|
| 1 Repeatability | Declarative apply; Deployment / StatefulSet reconcile; PVC outlives the pod | Delete deploy/sts/svc/cm/secret; keep PVC; re-apply `manifests/` | All three Ready; POST 200; **rows unchanged**; PVC ID unchanged; pod names/IPs change | Ready in **28 s**, still v1. Rows **21→21**. PVC `pvc-e4de82a2-…` same. Names/IPs changed (`mysql-0` name kept, IP `10.244.2.10`→`10.244.2.11`). Negative control: delete PVC → `pvc-ac0623e7-…`, **rows: 0** |
| 2 Scaling | Deployment replicas + Service load balancing | Same 1,500 POST / 20-way batch, warm-up discarded, 3 runs; only product replicas 1 vs 3 | Throughput up, mean latency down; gain **&lt; 3×** (one laptop, one MySQL); every replica gets some traffic | 1 replica median **604 req/s**, 2.48 s, mean 32.5 ms, p95 83.7 ms, errors 0. 3 replicas median **1,037 req/s (1.72×)**, 1.45 s, mean 18.4 ms, p95 84.7 ms, errors 0. Split 38% / 33% / 29%. p95 did **not** improve |
| 3 Failure | ReplicaSet replaces a missing pod; readiness keeps `0/1` out of the Service | Delete the only product pod while `loop` runs | T1 (replacement visible) fast; client errors until Ready; coupon/MySQL untouched | T0→T1 **64 ms**. First `1/1` ~**47 s**. T2 (first 200 after outage) **48.5 s**. 542 req: 490×200, **52×000** (~9.6%). Coupon and `mysql-0` RESTARTS 0 |
| 4 Safe change | RollingUpdate `maxUnavailable: 0`, `maxSurge: 1` in the YAML; readiness gating; `rollout undo` | Good: apply v2. Bad: wrong JDBC URL. Then undo | `/actuator/info` v1 then v2; surge pod `0/1`; old pod keeps serving; undo recovers | Good: 1,940 POST, **1,938×200, 2×000**. Bad: stays `0/1`, version still v2. Undo: 723 POST all 200, 337 version samples all v2; same good pod kept |

Architecture (screen 0:00–1:30): client → NodePort **30090** → productservice → couponservice (ClusterIP); both JDBC → StatefulSet mysql → PVC. ConfigMap + Secret outside the image. Non-root.

---

## Before recording (not on camera)

One terminal for the whole recording.

```bash
cd /Users/emma/cd-assignment/ca2-k8s
# paste shell-functions.md
./reset.sh
kn get pods
curl -s -m 2 localhost:30090/actuator/info; echo
kind load docker-image productservice:v2 --name kind-local-k8s
docker exec kind-local-k8s-control-plane crictl images | grep productservice
warm

# Separate terminal. Ports: Compose 19090/19091, kind 30090 (already in use, do not reuse).
crows(){ docker compose exec -T mysql mysql -uroot -pchange-me-lab-only -N -e 'select count(*) from servicedb.product' 2>/dev/null; }
START=$(perl -MTime::HiRes=time -e 'print time')
docker compose up -d --wait
perl -MTime::HiRes=time -e 'printf "compose up --wait: %.1fs\n", time-'"$START"
docker compose ps
curl -sS -X POST http://localhost:19091/couponapi/coupons -H 'Content-Type: application/json' \
  -d '{"code":"SAVE10","discount":10,"expDate":"2030-12-31"}'; echo
curl -sS -X POST http://localhost:19091/couponapi/coupons -H 'Content-Type: application/json' \
  -d '{"code":"SAVE20","discount":20,"expDate":"2030-12-31"}'; echo
curl -sS -X POST localhost:19090/productapi/products -H 'Content-Type: application/json' \
  -d '{"name":"compose-check","description":"x","price":100,"couponCode":"SAVE10"}'; echo
echo "rows before down: $(crows)"
docker compose down          # never -v
docker compose up -d --wait
echo "rows after up: $(crows)"
docker compose ps
```

Leave Compose **up** for the camera. First `up --wait` may pull `mysql:8.0` and take minutes (JVM). `down`/`up` on camera will also wait on health, so do that cycle off camera and only **replay the three outputs** if the clock is tight. Screenshot `compose ps` for report §3.2.

---

## 0:00–1:30 Architecture + cluster already up

Mention: architecture + cluster already up. Point at `reset.sh` and `shell-functions.md`; do not walk the code.

```bash
kubectl --context kind-kind-local-k8s get nodes
kubectl --context kind-kind-local-k8s get ns
kn get deploy,sts,svc,pvc
kn get pods -o wide
docker ps --filter name=kind-local-k8s --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}'
```

Show: 3 nodes Ready; `catalogue`; 2 Deployments + StatefulSet; PVC Bound; 3 pods 1/1; `0.0.0.0:30090`. No extra monitoring stack.

---

## 1:15–2:15 Compose baseline (not Experiment 1)

Mention: Compose working on 19090; then solves / does not. Same terminal as the off-camera Compose prep. Do not curl **30090**. Do not `down -v`.

```bash
docker compose ps
curl -sS -X POST localhost:19090/productapi/products \
  -H 'Content-Type: application/json' \
  -d '{"name":"compose-live","description":"x","price":100,"couponCode":"SAVE10"}'; echo
curl -sS localhost:19090/productapi/products; echo
echo "rows: $(crows)"
```

If the `down`/`up` cycle was already done off camera, scroll to those two `rows before/after` lines (same number) instead of running `down` live.

If there is time and Compose is already warm:

```bash
echo "rows before down: $(crows)"
docker compose down
docker compose up -d --wait
echo "rows after up: $(crows)"
docker compose ps
```

On screen: three services running, MySQL **healthy**; POST then GET/rows; `down`/`up` without `-v` keeps the count.

Mention: one file, names, volume. No reconcile, no rolling update, no Service in front of replicas → Kubernetes experiments next.

---

## 2:15–3:00 Experiment 1 Repeatability (Kubernetes)

Mention: controllers + PVC. Report: Ready **28 s**, rows **21**, PVC `pvc-e4de82a2-…` same, names/IPs changed. Negative control `rows: 0` is step 1-5 — **off camera** (it wipes data needed for Experiments 2–4).

`cd` must be `ca2-k8s` or `apply` prints `recreate: 2s` with nothing rolled out. Gate first: three pods `1/1`, `version: v1`. Live names/IDs will not match the report.

**1-1 before** (20 POSTs then snapshot). If `rows` is already 21, skip the loop.

```bash
for i in $(seq 1 20); do
  curl -s -o /dev/null -X POST localhost:30090/productapi/products \
    -H 'Content-Type: application/json' \
    -d '{"name":"p'"$i"'","description":"x","price":100,"couponCode":"SAVE10"}'
done
snap
kn get pvc
```

Expect: three `1/1 Running`; `version: {"app":{"version":"v1"}}`; `rows: 21`; PVC `data-mysql-0` Bound. Copy the `VOLUME` id.

**1-2 delete runtime, keep the PVC** (do not add `pvc` here):

```bash
kn delete deploy,sts,svc,cm,secret --all --wait=true
kn wait --for=delete pod --all --timeout=90s
kn get all,pvc
```

Expect: no Deployments/Services/pods; PVC still Bound to the **same** volume id.

**1-3 re-apply the same files, time to Ready:**

```bash
S=$(date +%s)
kk apply -f manifests/00-namespace.yaml -f manifests/10-config.yaml -f manifests/20-mysql.yaml
kn rollout status sts/mysql --timeout=240s
kk apply -f manifests/30-couponservice.yaml -f manifests/31-productservice.yaml
kn rollout status deploy/couponservice --timeout=240s
kn rollout status deploy/productservice --timeout=240s
echo "recreate: $(( $(date +%s) - S ))s"
```

Expect: MySQL complete; both Deployments `successfully rolled out`; `recreate:` about **28 s**. If apply cannot find `manifests/`, the time is invalid.

**1-4 after** (same snapshot as 1-1):

```bash
snap
kn get pvc
curl -s -m 2 -o /dev/null -w 'POST -> HTTP %{http_code}\n' \
  -X POST localhost:30090/productapi/products \
  -H 'Content-Type: application/json' \
  -d '{"name":"after","description":"x","price":100,"couponCode":"SAVE10"}'
```

Expect: new pod names and IPs (`mysql-0` name kept); version still `v1`; **same** PVC id; rows still **21** (or 22 if you ran the extra POST). Coupons are still on the volume, so Experiments 2–4 can continue.

**1-5 negative control — do not run on camera.** Wipes the volume. Report only / screenshots. After this you must `./reset.sh` before Experiment 2.

```bash
kn delete deploy,sts,svc,cm,secret,pvc --all --wait=true
kn wait --for=delete pod --all --timeout=90s
S=$(date +%s)
kk apply -f manifests/00-namespace.yaml -f manifests/10-config.yaml -f manifests/20-mysql.yaml
kn rollout status sts/mysql --timeout=240s
kk apply -f manifests/30-couponservice.yaml -f manifests/31-productservice.yaml
kn rollout status deploy/couponservice --timeout=240s
kn rollout status deploy/productservice --timeout=240s
echo "recreate: $(( $(date +%s) - S ))s"
kn get pvc
echo "rows: $(rows)"
```

Expect: **new** volume id (`pvc-ac0623e7-…` in the report); `rows: 0`.

---

## 3:00–5:00 Experiment 2

Mention: 1 vs 3, same batch. Numbers: 604 → 1,037 req/s (1.72×), p95 same.

```bash
kn get deploy productservice
kn get pods -l app=productservice -o wide
cnt > /tmp/c0.txt
bench 1500 /tmp/live-1.txt
cntdiff
kn scale deploy/productservice --replicas=3
kn rollout status deploy/productservice --timeout=180s
kn get pods -l app=productservice -o wide
cnt > /tmp/c0.txt
bench 1500 /tmp/live-3.txt
cntdiff
```

Live batch may differ. Conclusion = report medians 604 vs 1,037 req/s (1.72×), p95 unchanged. If rollout still waiting at 5:00, stop and use the table.

---

## 5:00–7:00 Experiment 3

Mention: kill one product pod while requests run. T1 fast, client `000` until Ready. 48.5 s, 52 errors. Coupon/MySQL untouched.

```bash
kn scale deploy/productservice --replicas=1
kn rollout status deploy/productservice --timeout=120s
loop > /tmp/loop3.txt & LOOP=$!
sleep 5
kn get pods -o wide
tail -5 /tmp/loop3.txt
POD=$(kn get pods -l app=productservice -o jsonpath='{.items[0].metadata.name}')
echo "T0: $(now)  deleting $POD"
kn delete pod "$POD" --wait=false
for i in $(seq 1 55); do echo "$(now) $(kn get pods -l app=productservice --no-headers | tr '\n' ' ')"; sleep 1; done
```

Ctrl-C `for` when replacement is `1/1`, then:

```bash
kill $LOOP
awk '{print $2}' /tmp/loop3.txt | sort | uniq -c
awk '$2!=200' /tmp/loop3.txt | sed -n '1p;$p'
awk '$2!=200{f=1;next} f&&$2==200{print $1; exit}' /tmp/loop3.txt
kn get pods -o wide
kn get events --sort-by=.lastTimestamp | grep productservice | tail -8
```

Shape: T1 fast, long `0/1`, client `000`, coupon/MySQL still. Report: 52×000, T2 = 48.5 s.

---

## 7:00–9:00 Experiment 4

Two files. Speak report numbers (2 × `000` on the good roll). If jsonpath shows `25%`, `kk apply -f manifests/31-productservice.yaml` first.

```bash
kn get deploy productservice -o jsonpath='replicas={.spec.replicas} maxUnavailable={.spec.strategy.rollingUpdate.maxUnavailable} maxSurge={.spec.strategy.rollingUpdate.maxSurge}{"\n"}'
curl -s -m 2 localhost:30090/actuator/info; echo

kk apply -f experiments/productservice-v2.yaml
kn rollout status deploy/productservice --timeout=180s
kn get pods -l app=productservice -o wide
curl -s -m 2 localhost:30090/actuator/info; echo

kk apply -f experiments/productservice-broken.yaml
sleep 25
kn get pods -l app=productservice -o wide
curl -s -m 2 localhost:30090/actuator/info; echo
kn get events --sort-by=.lastTimestamp | grep productservice | tail -6

kn rollout undo deploy/productservice
kn rollout status deploy/productservice --timeout=120s
kn get pods -l app=productservice -o wide
curl -s -m 2 localhost:30090/actuator/info; echo
kn rollout history deploy/productservice
```

Point at: `maxUnavailable=0 maxSurge=1`; info v1 then v2; two pods then old Terminating; bad `0/1`, old `1/1`; undo still v2. Do not wait for the bad pod to become Ready.

---

## 9:00–12:00 Evaluation (numbers only)

Mention: four experiments already shown. Next step: backup.

- Repeatable: 28 s, rows 21, PVC kept; delete PVC → rows 0.
- Scale: 604 → 1,037 req/s (1.72×), mean better, p95 not.
- Heal: replacement 64 ms, client gap 48.5 s, 52×000, coupon/MySQL untouched.
- Change: 2 failed POSTs on good rollout; bad gated; undo no extra JVM.
- Limit: one PVC, one MySQL, three node containers on one laptop. Next step: back up the database, not more product replicas and not a monitoring stack first.

---

## Do not

- Create the cluster or install extra components on camera.
- `docker compose up` on camera (already healthy on 19090).
- Curl Compose on 30090.
- Redo Experiment 1 delete / delete the PVC / `./reset.sh` between replica benches.
- `warm` on camera.
- Apply v2 unless `crictl` lists v1 and v2.
- Wait for the bad pod to become Ready.
- Hide `000`. Undo returns good **v2**, not v1.
