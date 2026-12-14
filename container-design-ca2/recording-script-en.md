# Recording script

Limit: 12 minutes. Aim for 10 to 11. Camera on.

This is a live briefing, not a replay of all four experiments. The report already has the full measurements. On camera, do four things: show the cluster running, show Compose already up (do not wait for `compose up` on camera), run one short command sequence for Experiments 2, 3 and 4, and explain what the result means. Do not delete Kubernetes objects for Experiment 1 on camera. Do not narrate installation steps, and do not read the report aloud.

Pod names, timestamps and counts on camera will not match the report exactly. Speak the report numbers written below. If a live run goes the other way (for example three replicas slower than one), say the new pods are not warm yet and the comparison is the median of the three warmed runs in the report. Do not change the conclusion.

## Timing

| Time | Topic | What to do |
|---|---|---|
| 0:00–1:30 | Problem and architecture | Problem, three design choices, show the cluster running |
| 1:30–3:00 | Compose baseline; Experiment 1 Repeatability | Show `docker-compose.yml`, `compose ps`, one health check and one POST on port 19090; then speak Experiment 1 numbers (do not delete pods or the PVC) |
| 3:00–5:00 | Experiment 2 Scaling | One bench at 1 replica, scale to 3, one bench again |
| 5:00–7:00 | Experiment 3 Failure and recovery | Delete the only product pod; show replacement and client `000` |
| 7:00–9:00 | Experiment 4 Safe change | v1 to v2, bad update stays `0/1`, `rollout undo` |
| 9:00–11:30 | Evaluation | Strengths, limits, next step: back up the data first |

## Before recording (not on camera)

Stay in one terminal for the whole recording. A new terminal loses the functions and `$L1` / `$L2`. Do not `clear` unless a step below says so.

```bash
cd /Users/emma/cd-assignment/ca2-k8s
# Paste the whole function block from shell-functions.md into this terminal
./reset.sh
# Gate: all three pods 1/1 and version v1 before continuing
kn get pods
curl -s -m 2 localhost:30090/actuator/info; echo
kind load docker-image productservice:v2 --name kind-local-k8s
docker exec kind-local-k8s-control-plane crictl images | grep productservice
# Both v1 and v2 must be listed. Last time, without this load, rollout stopped at ImagePullBackOff
warm
# Compose on host port 19090 so it does not clash with kind NodePort 30090.
# Needs docker-compose.yml in this folder. If the file is missing, this block cannot run.
docker compose up -d --wait
docker compose ps
curl -s -m 2 localhost:19090/actuator/health; echo
```

`warm` runs 26 batches and takes about one to two minutes. The last printed line is enough. It does not go in the report and it does not go on camera. `./reset.sh` deletes the data volume, so Experiment 1's 21 rows cannot be reproduced during the recording. Those numbers are spoken only. `docker compose up` stays off camera for the same reason as `./reset.sh`: it can take a minute. On camera only show that it is already working.

## 0:00–1:30 Opening — Problem and architecture

Say:

> The question is whether this product, coupon and MySQL deployment can be recreated, scaled, recovered after a failure, and changed safely, and which limits remain.
>
> productservice is the only service exposed outside the cluster, on NodePort 30090. It calls couponservice, which stays inside the cluster. Both reach MySQL over JDBC. MySQL is a StatefulSet, and the data is on a PVC.
>
> Three design choices. The containers run as non-root. Configuration and the database password sit in a ConfigMap and a Secret, not in the image. Business data sits on a volume, not in the container layer.

Then run:

```bash
kubectl --context kind-kind-local-k8s get nodes
kubectl --context kind-kind-local-k8s get ns
kn get deploy,sts,svc,pvc
kn get pods -o wide
docker ps --filter name=kind-local-k8s --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}'
```

Point at: three nodes `Ready`; namespace `catalogue`; `couponservice` and `productservice` as Deployments and `mysql` as a StatefulSet; the PVC `Bound`; three pods `1/1`; the control-plane publishing `0.0.0.0:30090->30090/tcp`.

Say:

> The cluster was created before recording: one control-plane and two workers, all containers on this laptop. The numbers that follow come from one workload. This is not an installation walkthrough.

## 1:30–3:00 Compose baseline and Experiment 1 Repeatability

Compose is already up from the pre-recording block. Do not run `docker compose up` here. Product in Compose is on **19090**; Kubernetes stays on **30090**. Do not curl 30090 in this section.

```bash
ls docker-compose.yml
docker compose config --services
docker compose ps
curl -s -m 2 localhost:19090/actuator/health; echo
curl -s -m 2 localhost:19090/actuator/info; echo
curl -s -m 2 -o /dev/null -w 'POST compose -> HTTP %{http_code} %{time_total}s\n' \
  -X POST localhost:19090/productapi/products \
  -H 'Content-Type: application/json' \
  -d '{"name":"compose-check","description":"x","price":100,"couponCode":"SAVE10"}'
```

Point at: the file exists; services are `mysql`, `couponservice`, `productservice`; all containers `healthy` / running; health `UP`; POST HTTP 200. If POST is not 200, still show health and say coupon seed is a Compose start step, not a Kubernetes failure.

Say:

> Compose uses the same three services: MySQL, coupon and product, one network and one named volume. `depends_on` is gated on health checks, so the applications start only after MySQL is healthy. One `docker compose up -d` brings that topology up.
>
> What it solves: one file describes the topology, services find each other by name, and data lives on a volume. What it does not solve: nothing reconciles actual state back to the declared state, so a dead container only comes back if a restart policy says so; changing an image means stopping and creating again, which leaves a gap; extra replicas have no load balancer in front of them, so they do not share one published port cleanly. Those gaps are what the Kubernetes runs are answering.

Then Experiment 1. Full commands are in `recording-script-en-v2.md` section **2:15–3:00**. Short form (keep PVC; skip 1-5 on camera):

```bash
# 1-1  (skip the loop if rows is already 21)
for i in $(seq 1 20); do
  curl -s -o /dev/null -X POST localhost:30090/productapi/products \
    -H 'Content-Type: application/json' \
    -d '{"name":"p'"$i"'","description":"x","price":100,"couponCode":"SAVE10"}'
done
snap
kn get pvc

# 1-2  keep PVC — do not add pvc to this delete
kn delete deploy,sts,svc,cm,secret --all --wait=true
kn wait --for=delete pod --all --timeout=90s
kn get all,pvc

# 1-3  must be in ca2-k8s
S=$(date +%s)
kk apply -f manifests/00-namespace.yaml -f manifests/10-config.yaml -f manifests/20-mysql.yaml
kn rollout status sts/mysql --timeout=240s
kk apply -f manifests/30-couponservice.yaml -f manifests/31-productservice.yaml
kn rollout status deploy/couponservice --timeout=240s
kn rollout status deploy/productservice --timeout=240s
echo "recreate: $(( $(date +%s) - S ))s"

# 1-4
snap
kn get pvc
```

Report numbers if live IDs differ: Ready **28 s**, rows **21**, PVC `pvc-e4de82a2-…`. Do not run 1-5 (`delete … pvc`) on camera.

## 3:00–5:00 Experiment 2 Scaling: one replica against three

Conclusions from the report. Speak these. Do not replace them with whatever one live batch happens to print.

- Workload: 1,500 POSTs, 20-way, `curl --parallel`. Warm-up batches were discarded. Each configuration was measured three times. Only the `productservice` replica count changed. There was no second `./reset.sh` between the two configurations.
- One replica, three runs: 604, 570 and 677 req/s, all `errors=0`. Median 604 req/s, batch 2.48 s, mean 32.5 ms, p95 83.7 ms. All 4,500 requests hit the same pod.
- Three replicas, three runs: 1,323, 1,037 and 924 req/s, all `errors=0`. Median 1,037 req/s (1.72×), batch 1.45 s, mean 18.4 ms, p95 84.7 ms.
- Combined over those three runs, 4,500 requests: 1,710 / 1,466 / 1,324, about 38% / 33% / 29%. Every pod received traffic.
- The throughput ranges do not overlap, and the mean-latency ranges do not overlap. The p95 ranges do overlap, so three replicas did not improve the tail. Three times one-replica throughput would be about 1,812 req/s. This run did not reach that.

On camera, only show that the same workload is applied after the replica count changes. The one-replica `warm` already ran before recording.

```bash
kn get deploy productservice
kn get pods -l app=productservice -o wide
cnt > /tmp/c0.txt
bench 1500 /tmp/live-1.txt
cntdiff
```

Point at: READY `1/1` and a single pod; this batch `errors=0`; `cntdiff` shows every request on that one pod.

Say:

> In the report, the median of the three one-replica runs is 604 requests per second, mean latency about 33 milliseconds, p95 about 84 milliseconds. Of the 9,000 requests, the 4,500 on this side were all HTTP 200. An earlier sequence on the same pod, before warm-up, climbed from the low nineties into the hundreds. That sequence is not used. It measured the JVM warming up, not the replica count.

Then scale. New pods have to pass the startup probe, which can take tens of seconds. Keep talking through that wait. Do not run `warm` again.

```bash
kn scale deploy/productservice --replicas=3
kn rollout status deploy/productservice --timeout=180s
kn get pods -l app=productservice -o wide
cnt > /tmp/c0.txt
bench 1500 /tmp/live-3.txt
cntdiff
```

Point at: `successfully rolled out`, READY `3/3`, three pods `1/1`; `cntdiff` shows a request count above zero on each pod.

Say:

> After warm-up, the report median for three replicas is 1,037 requests per second, about 1.72 times, not 3 times. The slowest three-replica run was still faster than the fastest one-replica run. Mean latency fell from about 33 milliseconds to 18. p95 stayed around 84 milliseconds. All three pods received traffic, about 38, 33 and 29 percent, because curl reused 20 connections. Two of the three pods landed on the same worker. A shared laptop and a single MySQL instance are a plausible reason the gain stopped short of 3 times. This run did not separate those two, so that stays a hypothesis.
>
> If this live batch is slower than the one-replica batch, the new pods have only just started. The conclusion is the median after warm-up in the report.

If `rollout status` is still waiting when the clock reaches 5:00, stop there. Finish with the distribution and the 1.72× from the paragraph above. Do not add a 25-batch warm-up on camera.

## 5:00–7:00 Experiment 3 Failure and recovery: delete the product pod

Return to one replica as soon as the previous section ends. Still do not run `./reset.sh`. Reset would delete the volume and add another full wait.

```bash
kn scale deploy/productservice --replicas=1
kn rollout status deploy/productservice --timeout=120s
loop > /tmp/loop3.txt & LOOP=$!
sleep 5
kn get pods -o wide
tail -5 /tmp/loop3.txt
```

Point at: one product pod at `1/1`; several consecutive `200` lines in `tail`. Coupon and `mysql-0` show RESTARTS 0.

```bash
POD=$(kn get pods -l app=productservice -o jsonpath='{.items[0].metadata.name}')
echo "T0: $(now)  deleting $POD"
kn delete pod "$POD" --wait=false
for i in $(seq 1 55); do echo "$(now) $(kn get pods -l app=productservice --no-headers | tr '\n' ' ')"; sleep 1; done
```

While that loop runs, say:

> T0 is the moment the delete is issued. T1 is the first time a replacement pod appears. In the report, T1 is 64 milliseconds after T0, and the new pod is already Pending. The container is Running about two seconds later, but it stays 0/1 until the startup probe can connect. In the report the first 1/1 is 47 seconds after T0. That gap is not the controller failing to notice the deletion. The new JVM is not listening yet.

Ctrl-C the `for` loop once the timeline shows the new pod `1/1 Running`, then:

```bash
kill $LOOP
echo "--- status ---"
awk '{print $2}' /tmp/loop3.txt | sort | uniq -c
echo "--- first and last non-200 ---"
awk '$2!=200' /tmp/loop3.txt | sed -n '1p;$p'
echo "--- T2 ---"
awk '$2!=200{f=1;next} f&&$2==200{print $1; exit}' /tmp/loop3.txt
kn get pods -o wide
kn get events --sort-by=.lastTimestamp | grep productservice | tail -8
```

Point at: a block of `200` and a block of `000`. Status `000` means curl got no HTTP response. It is not an application 500. Events include Killing, Scheduled, Started, and `Startup probe failed` on the new pod. Coupon and `mysql-0` keep their original names and RESTARTS 0.

Say:

> In the report that observation was 542 requests: 490 with status 200 and 52 with status 000, about 9.6 percent. The failures started 0.3 seconds after T0 and formed one contiguous block, with no successful request inside it. The first 200 after the outage was 48.5 seconds after T0. Coupon and MySQL did not restart. With one replica, Kubernetes replaces the pod by itself, and for that whole window the client has no ready backend.

The live count does not have to be 52, and the live recovery does not have to be 48.5 seconds. Describe the shape: a replacement pod appears quickly, it stays `0/1` for a long time, the client sees `000`, and the other two services do not move.

## 7:00–9:00 Experiment 4 Safe change: good update, bad update, rollback

The v2 image was loaded into kind before recording. Do not replay the ImagePullBackOff on camera. Keep all of Experiment 4 in this same terminal.

Leave the replica count at 1. If the previous section already ended at 1, skip the scale.

```bash
kn scale deploy/productservice --replicas=1
kn rollout status deploy/productservice --timeout=120s
kn get deploy productservice -o jsonpath='replicas={.spec.replicas} maxUnavailable={.spec.strategy.rollingUpdate.maxUnavailable} maxSurge={.spec.strategy.rollingUpdate.maxSurge}{"\n"}'
curl -s -m 2 localhost:30090/actuator/info; echo
kn rollout history deploy/productservice
loop > /tmp/loop4a.txt & L1=$!
verloop > /tmp/ver4a.txt & L2=$!
sleep 3
kk apply -f experiments/productservice-v2.yaml
kn rollout status deploy/productservice --timeout=180s
kn get pods -l app=productservice -o wide
curl -s -m 2 localhost:30090/actuator/info; echo
```

Point at: `successfully rolled out`; the new pod `1/1`; the old pod `Terminating`; `/actuator/info` reporting `v2`. v1 and v2 are the same application code. Only the version string changed.

During the wait, one sentence is enough: the YAML sets `maxUnavailable: 0` and `maxSurge: 1`, so the old pod keeps serving until the new one is Ready.

After the rollout succeeds:

```bash
sleep 2; kill $L1 $L2
echo "--- status ---"
awk '{print $2}' /tmp/loop4a.txt | sort | uniq -c
echo "--- non-200 ---"
awk '$2!=200' /tmp/loop4a.txt | head -5
echo "--- versions ---"
awk '{print $2}' /tmp/ver4a.txt | uniq -c
```

Say:

> In the report, that good update was 1,940 POSTs: 1,938 with status 200 and 2 with status 000, both in the cutover second, plus one `unreachable` version sample. It was not zero failures. The long run of v1 samples was the wait while the image was not yet loaded into the node. The old pod kept serving. It was not a multi-minute outage. Once the image was on the node, the old pod was removed only after the new one was 1/1.

Then the bad update. Do not wait for the bad pod to become Ready.

```bash
loop > /tmp/loop4b.txt & L1=$!
verloop > /tmp/ver4b.txt & L2=$!
kk apply -f experiments/productservice-broken.yaml
sleep 25
kn get pods -l app=productservice -o wide
curl -s -m 2 localhost:30090/actuator/info; echo
kn get events --sort-by=.lastTimestamp | grep productservice | tail -6
```

Point at: the new pod `0/1` (it may already show one restart), while the previous good v2 pod is still `1/1`; the version is still `v2`; the event is `Startup probe failed` on the new pod. The flaw is `jdbc:mysql://no-such-db:3306/servicedb`.

```bash
kn rollout undo deploy/productservice
kn rollout status deploy/productservice --timeout=120s
sleep 2; kill $L1 $L2
kn get pods -l app=productservice -o wide
curl -s -m 2 localhost:30090/actuator/info; echo
echo "--- status ---"
awk '{print $2}' /tmp/loop4b.txt | sort | uniq -c
echo "--- versions ---"
awk '{print $2}' /tmp/ver4b.txt | uniq -c
kn rollout history deploy/productservice
```

Point at: `rolled back`, then `successfully rolled out` with no long wait; the same `1/1` v2 pod, same IP; the bad pod is gone. The `loop4b` counts should be all `200`, and the version samples all `v2`. History will be missing revision 2. Undo reuses that ReplicaSet and renumbers it. That is expected. It is not a failed rollback.

Say:

> In the report, the bad update and the undo were one loop: 723 requests, all 200, and 337 version samples, all v2. The bad pod never joined the Service. Undo did not start another JVM. It left the same good v2 pod in place.

## 9:00–11:30 Evaluation — what Kubernetes solved, what remains, next step

Say:

> Kubernetes did four things. The deployment can be recreated from the manifests, back to Ready in 28 seconds, with the data still on the original volume. Deleting the volume drops the row count to zero. Three product replicas raised throughput from 604 to 1,037 requests per second, about 1.72 times. Mean latency improved. p95 did not. After the only product pod was deleted, a replacement existed in 64 milliseconds, but the client had no successful response for 48.5 seconds, and 52 requests were curl status 000. Coupon and MySQL did not move. The good rollout cost 2 failed requests. The bad database address was kept off Ready, and one undo removed it.
>
> What it did not do is protect the data. The business data lives on one PVC and one MySQL. An application pod heals itself. The volume does not. The three nodes are also containers on one laptop, so the scaling result is scheduling and load balancing, not capacity on separate machines.
>
> The next step is not more replicas, and it is not a monitoring stack first. Back up the database, then consider replication or a managed database. Extra product replicas do not restore a deleted volume.

## Do not

- Do not create the cluster on camera, and do not narrate installation.
- Do not run `docker compose up` on camera; it must already be healthy on port 19090.
- Do not curl Compose on 30090. That port is kind.
- Do not redo the Experiment 1 delete and recreate, and do not delete the PVC.
- Do not run `./reset.sh` between the one-replica and three-replica measurements in Experiment 2.
- Do not run `warm` on camera.
- Do not `apply` v2 until `crictl images` shows both v1 and v2.
- Do not wait for the bad pod to become Ready.
- `rollout undo` returns the good v2, not v1.
- Do not hide `000` or `unreachable`. The report conclusion is that the good update had 2 failures.
