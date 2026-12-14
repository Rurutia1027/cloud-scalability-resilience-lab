#!/bin/sh
# Reset the lab to the baseline: wipes namespace "catalogue" (including the DB volume),
# redeploys v1 from manifests/, seeds two coupons, and verifies. The kind cluster is kept.
set -eu
cd "$(dirname "$0")"
C=kind-kind-local-k8s
K="kubectl --context $C"
N="$K -n catalogue"

echo "== delete namespace (all data is wiped) =="
$K delete namespace catalogue --ignore-not-found --wait=true

echo "== make sure v1 images are in the cluster =="
for i in couponservice:v1 productservice:v1; do
  docker image inspect "$i" >/dev/null 2>&1 || { echo "missing local image $i"; exit 1; }
done
kind load docker-image couponservice:v1 productservice:v1 --name kind-local-k8s >/dev/null 2>&1

echo "== deploy: MySQL first, then the services =="
$K apply -f manifests/00-namespace.yaml -f manifests/10-config.yaml -f manifests/20-mysql.yaml
$N rollout status sts/mysql --timeout=240s
$K apply -f manifests/30-couponservice.yaml -f manifests/31-productservice.yaml
$N rollout status deploy/couponservice --timeout=240s
$N rollout status deploy/productservice --timeout=240s

echo "== seed coupons =="
$N port-forward svc/couponservice 19091:9091 >/dev/null 2>&1 &
PF=$!
trap 'kill $PF 2>/dev/null' EXIT
sleep 3
for body in '{"code":"SAVE10","discount":10,"expDate":"2030-12-31"}' '{"code":"SAVE20","discount":20,"expDate":"2030-12-31"}'; do
  curl -sS -X POST http://localhost:19091/couponapi/coupons -H 'Content-Type: application/json' -d "$body"; echo
done

echo "== verify =="
curl -sS localhost:30090/actuator/info; echo
curl -sS -o /dev/null -w 'POST product -> HTTP %{http_code}\n' -X POST localhost:30090/productapi/products \
  -H 'Content-Type: application/json' -d '{"name":"reset-check","description":"x","price":100,"couponCode":"SAVE10"}'
$N get pods
