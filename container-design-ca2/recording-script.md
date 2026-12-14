# 录屏脚本

限时 12 分钟，目标 10 到 11 分钟。摄像头开着。

这是现场简报，不是把四个实验重放一遍。报告里已经有完整测量。镜头里只做三件事：集群正在运行、实验 2/3/4 各一段能支撑结论的命令、口头解释。实验 1 和 Compose 不在镜头里重做。不讲工具安装，不照读报告。

现场跑出来的 pod 名、时间和计数会和报告不完全一样。口播结论用下面写死的报告数字。如果现场这一轮和报告方向相反（例如 3 副本比 1 副本更慢），说「新 pod 还没预热，对比以报告里预热后的三次中位数为准」，不要改口。

## 时间

| 时间 | 做什么 |
|---|---|
| 0:00–1:30 | 问题、架构、三个设计选择，展示集群在跑 |
| 1:30–3:00 | 口播 Compose 解决了什么、没解决什么；口播实验 1 的已测结果 |
| 3:00–5:00 | 实验 2：1 副本打一轮，扩到 3，再打一轮 |
| 5:00–7:00 | 实验 3：删掉唯一的 product pod，看替换和客户端 `000` |
| 7:00–9:00 | 实验 4：v1→v2，坏更新停在 `0/1`，`rollout undo` |
| 9:00–11:30 | 评价和下一步：先备份数据 |

## 录前准备（不进画面）

同一个终端，全程不要新开，否则函数和 `$L1`/`$L2` 会丢。不要 `clear`，除非下面写了。

```bash
cd /Users/emma/cd-assignment/ca2-k8s
# 把 shell-functions.md 里的函数整段贴进这个终端
./reset.sh
# 门禁：三个 pod 都是 1/1，版本是 v1，再往下
kn get pods
curl -s -m 2 localhost:30090/actuator/info; echo
kind load docker-image productservice:v2 --name kind-local-k8s
docker exec kind-local-k8s-control-plane crictl images | grep productservice
# 这里必须同时看到 v1 和 v2。上次没 load 时，rollout 停在 ImagePullBackOff
warm
```

`warm` 会打 26 轮、大约一两分钟，最后一行打印出来即可，不进报告、不进镜头。`./reset.sh` 会删掉数据卷，所以实验 1 的 21 行不能在录屏里再复现，那些数字只口播。

## 0:00–1:30 开场

讲：

> 这个问题是：这套 product、coupon、MySQL 的部署，能不能重复建起来、扩容、在故障后恢复、以及安全地换版本。还剩哪些限制。
>
> productservice 对外，NodePort 30090。它调用只在集群内的 couponservice。两个都通过 JDBC 访问 MySQL。MySQL 是 StatefulSet，数据在 PVC 上。
>
> 三个设计选择。容器以非 root 运行。配置和数据库密码放在 ConfigMap 和 Secret 里，不写进镜像。业务数据放在卷上，不放在容器层里。

然后敲：

```bash
kubectl --context kind-kind-local-k8s get nodes
kubectl --context kind-kind-local-k8s get ns
kn get deploy,sts,svc,pvc
kn get pods -o wide
docker ps --filter name=kind-local-k8s --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}'
```

指给镜头：三个节点 `Ready`；namespace `catalogue`；`couponservice` 和 `productservice` 是 Deployment，`mysql` 是 StatefulSet；PVC `Bound`；三个 pod `1/1`；control-plane 上有 `0.0.0.0:30090->30090/tcp`。

讲：

> 集群是录之前建好的，一个 control-plane、两个 worker，都是这台笔记本上的容器。下面的数字是同一套负载测出来的，不是安装过程。

## 1:30–3:00 Compose 和实验 1（只讲，不敲重建）

讲：

> Compose 用同一个三个服务：MySQL、coupon、product，一个网络、一个命名卷。`depends_on` 带健康检查，所以 MySQL 健康之后应用才启动。一条 `docker compose up -d` 就能把拓扑拉起来。
>
> 它解决的是：一个文件描述拓扑，按名字发现服务，数据放在卷上。它没解决的是：没有控制器把实际状态收回声明状态，容器死了只靠重启策略；换镜像是停掉再创建，中间有空档；多副本前面没有负载均衡，不能干净地共用一个发布端口。这些缺口就是后面 Kubernetes 要回答的。
>
> 可重复性我已经测过，镜头里不再删一遍。同一套 manifest 重建，三个 workload 再次 Ready 用了 28 秒，版本仍是 v1。pod 名字和 IP 变了，`mysql-0` 这个名字保留、IP 变了。PVC 还是 `pvc-e4de82a2-4af4-475d-b403-0758a4954f67`，产品行数前后都是 21。把这块 PVC 也删掉之后，卷 ID 变成 `pvc-ac0623e7-e7d8-41dc-81bb-1ade6a4dfdaa`，行数是 0。所以数据在卷上，不在 pod 里。

不要在这里跑 `./reset.sh`，不要删 Deployment 或 PVC。

## 3:00–5:00 实验 2：1 个副本对 3 个副本

报告里的结论（口播用这些，不用镜头里偶然的一轮代替）：

- 负载：1500 个 POST，20 并发，`curl --parallel`，预热结果丢弃，每个配置测 3 次。只改 `productservice` 副本数，中间没有再跑 `./reset.sh`。
- 1 副本三次：604、570、677 req/s，错误都是 0。中位数 604 req/s，批次 2.48 秒，平均 32.5 ms，p95 83.7 ms。4500 个请求都在同一个 pod 上。
- 3 副本三次：1323、1037、924 req/s，错误都是 0。中位数 1037 req/s（1.72 倍），批次 1.45 秒，平均 18.4 ms，p95 84.7 ms。
- 三轮合计 4500 个请求的分布：1710 / 1466 / 1324，大约 38% / 33% / 29%。三个 pod 都有流量。
- 吞吐和平均延迟的范围没有重叠。p95 的范围重叠，3 副本没有把尾部变好。3 倍大约是 1812 req/s，没有达到。

镜头里只演示「同一负载、副本数变了」。录前已经 `warm` 过 1 副本。

```bash
kn get deploy productservice
kn get pods -l app=productservice -o wide
cnt > /tmp/c0.txt
bench 1500 /tmp/live-1.txt
cntdiff
```

指给镜头：READY `1/1`，只有一个 pod；这一轮 `errors=0`；`cntdiff` 里请求都在这一个 pod 上。

讲：

> 报告里 1 副本三次的中位数是每秒 604 个请求，平均大约 33 毫秒，p95 大约 84 毫秒，9000 次里这一侧 4500 次全是 200。没预热时同一 pod 会从九十多爬到一百多，那组数不用，因为它测的是 JVM 变热，不是副本数。

然后扩容。新 pod 要过启动探针，可能要几十秒，这段时间接着讲，不要重跑 `warm`。

```bash
kn scale deploy/productservice --replicas=3
kn rollout status deploy/productservice --timeout=180s
kn get pods -l app=productservice -o wide
cnt > /tmp/c0.txt
bench 1500 /tmp/live-3.txt
cntdiff
```

指给镜头：`successfully rolled out`，READY `3/3`，三个 pod 都是 `1/1`；`cntdiff` 三个 pod 的 requests 都大于 0。

讲：

> 报告里预热之后，3 副本中位数是每秒 1037，大约 1.72 倍，不是 3 倍。最慢的 3 副本一轮仍然比最快的 1 副本快。平均延迟从大约 33 毫秒降到 18 毫秒。p95 还是 84 毫秒左右，没有变好。三个 pod 都接到了流量，比例大约 38、33、29，因为 curl 复用了 20 条连接。两个 pod 落在同一个 worker 上。共享的这台机器和单个 MySQL 可能是没到 3 倍的原因，这次没有把它们拆开测，所以只当作假设。
>
> 镜头里这一轮如果比 1 副本慢，是因为新 pod 刚启动。结论用报告里预热后的中位数。

如果 `rollout status` 还没结束、时间已经到 5 分钟，停在这里，用上面这段口播把分布和 1.72 倍说完，不要在镜头里补 25 轮预热。

## 5:00–7:00 实验 3：删掉 product pod

先回到 1 个副本。这一步在上一段结束后立刻做，仍然不要 `./reset.sh`（reset 会删卷，也会多等一轮）。

```bash
kn scale deploy/productservice --replicas=1
kn rollout status deploy/productservice --timeout=120s
loop > /tmp/loop3.txt & LOOP=$!
sleep 5
kn get pods -o wide
tail -5 /tmp/loop3.txt
```

指给镜头：只有一个 product pod 是 `1/1`；`tail` 里连续几行是 `200`。coupon 和 `mysql-0` 的 RESTARTS 是 0。

```bash
POD=$(kn get pods -l app=productservice -o jsonpath='{.items[0].metadata.name}')
echo "T0: $(now)  deleting $POD"
kn delete pod "$POD" --wait=false
for i in $(seq 1 55); do echo "$(now) $(kn get pods -l app=productservice --no-headers | tr '\n' ' ')"; sleep 1; done
```

等的时候讲：

> T0 是发出 delete 的时刻。T1 是替换 pod 第一次出现。报告里 T1 比 T0 晚 64 毫秒，新 pod 已经在 Pending。容器大约 2 秒后就 Running，但一直是 0/1，直到启动探针能连上。报告里第一次 1/1 是 T0 之后 47 秒。这段空档不是控制器没发现，是新的 JVM 还没在听端口。

时间线里看到新 pod `1/1 Running` 就可以 Ctrl-C 停掉 `for` 循环，然后：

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

指给镜头：一批 `200` 和一批 `000`；`000` 是 curl 没有拿到 HTTP 响应，不是应用返回的 500。events 里有 Killing、Scheduled、Started，以及新 pod 上的 `Startup probe failed`。coupon 和 `mysql-0` 仍是原来的名字，RESTARTS 仍是 0。

讲：

> 报告里这次观察共 542 次请求，490 次 200，52 次 000，大约 9.6%。失败从 T0 后 0.3 秒开始，连成一块，没有夹着成功的请求。中断结束后的第一笔 200 在 T0 之后 48.5 秒。coupon 和 MySQL 没有重启。一个副本时，Kubernetes 会自己换 pod，但客户端这段时间没有可用后端。

现场的 52 和 48.5 秒不必逐位相同。讲形状：很快出现替换 pod，长时间 `0/1`，客户端是 `000`，另外两个服务不动。

## 7:00–9:00 实验 4：好的更新、坏的更新、回滚

v2 镜像已经在录前 load 进 kind。镜头里不要重演 ImagePullBackOff。整个实验 4 留在这个终端。

先把副本留在 1。如果上一段结束时已经是 1，跳过 scale。

```bash
kn scale deploy/productservice --replicas=1
kn rollout status deploy/productservice --timeout=120s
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

指给镜头：`successfully rolled out`；新 pod `1/1`；旧 pod `Terminating`；`/actuator/info` 是 `v2`。v1 和 v2 是同一份代码，只改了版本字符串。

等的时候可以讲一句：YAML 里写了 `maxUnavailable: 0` 和 `maxSurge: 1`，所以新 pod 没 Ready 之前，旧 pod 继续接流量。

rollout 成功后：

```bash
sleep 2; kill $L1 $L2
echo "--- status ---"
awk '{print $2}' /tmp/loop4a.txt | sort | uniq -c
echo "--- non-200 ---"
awk '$2!=200' /tmp/loop4a.txt | head -5
echo "--- versions ---"
awk '{print $2}' /tmp/ver4a.txt | uniq -c
```

讲：

> 报告里这次好的更新共 1940 个 POST，1938 个 200，2 个 000，都在切换的那一秒，另外版本采样里有一次 unreachable。不是零失败。前面很长一串 v1，是镜像还没 load 进节点时旧 pod 仍在服务，不是几分钟的宕机。镜像到位之后，旧 pod 是在新 pod 变成 1/1 之后才被删掉的。

接着坏更新。不要等坏 pod 变成 Ready。

```bash
loop > /tmp/loop4b.txt & L1=$!
verloop > /tmp/ver4b.txt & L2=$!
kk apply -f experiments/productservice-broken.yaml
sleep 25
kn get pods -l app=productservice -o wide
curl -s -m 2 localhost:30090/actuator/info; echo
kn get events --sort-by=.lastTimestamp | grep productservice | tail -6
```

指给镜头：新 pod `0/1`（可能会有一次重启），上一个好的 v2 pod 仍是 `1/1`；版本仍是 `v2`；事件是这个新 pod 的 `Startup probe failed`。坏的地方是 `jdbc:mysql://no-such-db:3306/servicedb`。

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

指给镜头：`rolled back` 然后很快 `successfully rolled out`；还是刚才那个 `1/1` 的 v2 pod，IP 没换；坏 pod 不见了。`loop4b` 这一段应全是 `200`，版本采样全是 `v2`。history 里会看到 revision 2 不见了，undo 会复用那个 ReplicaSet 并改编号，这是预期，不是回滚失败。

讲：

> 报告里坏更新加回滚这一段是 723 个请求，全部 200，337 次版本采样全是 v2。坏 pod 一直没进 Service。undo 没有再起一个新 JVM，留下的就是原来那个好的 v2 pod。

## 9:00–11:30 评价

讲：

> Kubernetes 做到的有四件。部署可以从 manifest 重建，28 秒回到 Ready，数据留在原来的卷上，删掉卷则行数归零。3 个 product 副本把吞吐从每秒 604 提到 1037，大约 1.72 倍，平均延迟变好，p95 没有。删掉唯一的 product pod 后，64 毫秒就有替换对象，但客户端有 48.5 秒拿不到成功响应，52 次是 curl 的 000；coupon 和 MySQL 没动。好的滚动更新有 2 次失败，坏的数据库地址被挡在 Ready 之外，一条 undo 就撤掉。
>
> 没做到的是数据本身。业务数据在一块 PVC、一个 MySQL 上。应用 pod 会自愈，卷不会。三个节点也在同一台笔记本上，所以扩容看到的是调度和负载均衡，不是独立机器的容量。
>
> 所以下一步不是再加副本，也不是先上监控。先做数据库备份，然后再考虑复制或者托管数据库。多出来的 product 副本补不回被删掉的卷。

## 不要做

- 不要现场创建集群，不要讲安装步骤。
- 不要重做实验 1 的删除和重建，不要删 PVC。
- 实验 2 的 1 副本和 3 副本之间不要 `./reset.sh`。
- 镜头里不要跑 `warm`。
- v2 没在 `crictl images` 里出现之前，不要 `apply` v2。
- 不要等坏 pod 变成 Ready。
- `rollout undo` 回到的是好的 v2，不是 v1。
- 不要把 `000` 或 `unreachable` 藏掉。报告结论就是好的更新有 2 次失败。
