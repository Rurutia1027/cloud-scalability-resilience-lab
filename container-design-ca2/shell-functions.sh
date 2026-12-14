kn(){ kubectl --context kind-kind-local-k8s -n catalogue "$@"; }
kk(){ kubectl --context kind-kind-local-k8s "$@"; }
now(){ perl -MTime::HiRes=time -e '@t=localtime(time); printf "%02d:%02d:%02d.%03d\n",$t[2],$t[1],$t[0],(time-int(time))*1000'; }
rows(){ kn exec mysql-0 -- sh -c 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -N -e "select count(*) from servicedb.product" 2>/dev/null'; }
snap(){ echo "== $(now)"; kn get pods -o wide; echo "version: $(curl -s -m 2 --retry 5 --retry-all-errors --retry-delay 1 localhost:30090/actuator/info)"; echo "rows: $(rows)"; }

cnt(){ for p in $(kn get pods -l app=productservice -o name | cut -d/ -f2); do
  n=$(kn get --raw "/api/v1/namespaces/catalogue/pods/$p:9090/proxy/actuator/prometheus" \
     | grep 'http_server_requests_seconds_count' | grep 'uri="/productapi/products"' | grep 'method="POST"' \
     | grep -o '} [0-9.]*' | awk '{print $2}'); echo "$p ${n:-0}"; done; }

loop(){ while true; do t=$(now); r=$(curl -s -o /dev/null -m 2 -w '%{http_code} %{time_total}' -X POST localhost:30090/productapi/products \
  -H 'Content-Type: application/json' -d '{"name":"loop","description":"x","price":100,"couponCode":"SAVE10"}'); echo "$t $r"; sleep 0.2; done; }

burst(){ curl --parallel --parallel-max 20 --parallel-immediate -s -o /dev/null -w '%{http_code} %{time_total}\n' \
  -X POST -H 'Content-Type: application/json' \
  -d '{"name":"b","description":"burst","price":100,"couponCode":"SAVE10"}' \
  "http://localhost:30090/productapi/products?n=[1-$1]"; }

summ(){ awk '$1!=200{e++} {s+=$2*1000; n++} END{printf "requests=%d errors=%d avg=%.1fms ",n,e+0,s/n}' "$1"
        awk '{print $2*1000}' "$1" | sort -n | awk '{a[NR]=$1} END{i=int(NR*0.95); if(i<1)i=1; printf "p95=%.1fms\n",a[i]}'; }

bench(){ local S E; S=$(perl -MTime::HiRes=time -e 'print time'); burst "$1" > "$2"; E=$(perl -MTime::HiRes=time -e 'print time')
  awk -v s="$S" -v e="$E" -v n="$1" 'BEGIN{printf "N=%d elapsed=%.2fs throughput=%.0f req/s\n", n, e-s, n/(e-s)}'; summ "$2"; }

warm(){ for i in $(seq 1 25); do bench 1500 /tmp/warm.txt >/dev/null; done; bench 1500 /tmp/warm.txt; }

cntdiff(){ cnt > /tmp/c1.txt; paste /tmp/c0.txt /tmp/c1.txt | awk '{printf "%s  requests=%d\n",$1,$4-$2}'; }

verloop(){ while true; do echo "$(now) $(curl -s -m 2 localhost:30090/actuator/info || echo unreachable)"; sleep 0.5; done; }