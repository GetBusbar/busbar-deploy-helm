#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export KUBECTL="$work/kubectl" HELM="$work/mock-helm" HANDOFF_TEST_DIR="$work"
export TARGET_KUBECONFIG="$work/target kubeconfig"
unset KUBECTL_REQUEST_TIMEOUT
cat > "$KUBECTL" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cd "$HANDOFF_TEST_DIR"
[[ $1 == --context && $2 == target-cluster ]] || exit 2
shift 2
if [[ ${REQUIRE_KUBECONFIG:-0} == 1 ]]; then
  [[ $1 == --kubeconfig && $2 == "$TARGET_KUBECONFIG" ]] || exit 2
  shift 2
fi
[[ $1 == --namespace && $2 == "${EXPECTED_NAMESPACE:-handoff-test}" && $3 == "--request-timeout=${EXPECTED_REQUEST_TIMEOUT:-30s}" ]] || exit 2
shift 3
case "$1" in
  auth)
    [[ $# == 4 && $2 == can-i && $4 == leases.coordination.k8s.io ]] || exit 2
    printf '%s\n' "$3" >> permissions
    if [[ $3 == "${DENIED_VERB:-}" ]]; then
      echo no
      exit 1
    fi
    echo yes
    ;;
  create)
    [[ $# == 3 && $2 == -f && $3 == - ]] || exit 2
    manifest=$(cat)
    ruby -ryaml -e '
      lease = YAML.safe_load(STDIN.read)
      metadata = lease.fetch("metadata")
      namespace = metadata.fetch("namespace")
      operation = ENV.fetch("EXPECTED_OPERATION")
      abort "unexpected Lease" unless
        lease["apiVersion"] == "coordination.k8s.io/v1" && lease["kind"] == "Lease" &&
        metadata["name"] == "handoff-team.prod" &&
        namespace.is_a?(String) && namespace == ENV.fetch("EXPECTED_NAMESPACE", "handoff-test") &&
        metadata.fetch("annotations")["busbar.dev/handoff-operation"] == operation &&
        lease.fetch("spec").fetch("holderIdentity").start_with?("#{operation}-")
    ' <<< "$manifest"
    printf 'create %s\n' "$EXPECTED_OPERATION" >> events
    if ! mkdir lease 2>/dev/null; then
      printf '%s\n' "$manifest" > rejected-lease
      echo 'AlreadyExists' >&2
      exit 1
    fi
    printf '%s\n' "$manifest" > lease/manifest
    if [[ -n ${CREATE_HOLD_FILE:-} ]]; then
      for (( i=0; i<3000; i++ )); do
        [[ -e $CREATE_HOLD_FILE ]] && break
        sleep 0.02
      done
    fi
    if [[ ${CREATE_RESPONSE_LOST:-0} == 1 ]]; then
      echo 'Lease create response lost' >&2
      exit 1
    fi
    ;;
  get)
    if [[ $2 == leases.coordination.k8s.io ]]; then
      [[ $# == 5 && $3 == handoff-team.prod && $4 == -o && $5 == json && -s lease/manifest ]] || exit 2
      printf 'get lease\n' >> events
      [[ ${GET_ERROR:-0} == 0 ]] || exit 1
      if [[ ${GET_ERROR_ONCE:-0} == 1 && ! -e transient-get ]]; then
        touch transient-get
        echo 'Lease GET failed temporarily' >&2
        exit 1
      fi
      ruby -ryaml -rjson -e '
        lease = YAML.safe_load(STDIN.read)
        lease["metadata"] ||= {}
        lease["metadata"].merge!("uid" => "lease-uid", "resourceVersion" => "17")
        puts JSON.generate(lease)
      ' < lease/manifest
      exit
    fi
    [[ $# == 6 && $2 == deployments,statefulsets,pods && $3 == --selector &&
       $4 == app.kubernetes.io/instance=team.prod && $5 == --output && $6 == json &&
       -s lease/manifest ]] || exit 2
    printf 'preflight\n' >> events
    cat resources
    ;;
  delete)
    [[ $# == 5 && $2 == --raw && $3 == "/apis/coordination.k8s.io/v1/namespaces/${EXPECTED_NAMESPACE:-handoff-test}/leases/handoff-team.prod" &&
       $4 == -f && $5 == - ]] || exit 2
    jq -e '. == {apiVersion: "v1", kind: "DeleteOptions", preconditions: {uid: "lease-uid", resourceVersion: "17"}}' >/dev/null
    printf 'delete\n' >> events
    if [[ ${REPLACE_ON_DELETE:-0} == 1 ]]; then
      printf 'spec:\n  holderIdentity: "replacement-holder"\n' > lease/manifest
      echo 'Conflict: Lease no longer matches delete preconditions' >&2
      exit 1
    fi
    [[ ${DELETE_ERROR:-0} == 0 ]] || exit 1
    rm lease/manifest
    rmdir lease
    ;;
  *) exit 2 ;;
esac
STUB
cat > "$HELM" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cd "$HANDOFF_TEST_DIR"
if [[ $1 == pull ]]; then
  [[ ! -e lease ]] || exit 2
  printf '%s\n' "$@" > pull-args
  [[ ${PULL_ERROR:-0} == 0 ]] || exit 1
  pull_dest=
  prev=
  for a in "$@"; do
    if [[ $prev == --destination ]]; then
      pull_dest=$a
      break
    fi
    prev=$a
  done
  [[ -n $pull_dest && -d $pull_dest ]] || exit 2
  if [[ -n ${PULL_CHART:-} ]]; then
    cp "$PULL_CHART" "$pull_dest/"
  elif [[ -n ${PULL_VALUES:-} ]]; then
    mkdir -p "$HANDOFF_TEST_DIR/pull-src/chart"
    printf 'apiVersion: v2\nname: chart\nversion: 0.1.0\n' > "$HANDOFF_TEST_DIR/pull-src/chart/Chart.yaml"
    printf '%s' "$PULL_VALUES" > "$HANDOFF_TEST_DIR/pull-src/chart/values.yaml"
    tar -czf "$pull_dest/chart-0.1.0.tgz" -C "$HANDOFF_TEST_DIR/pull-src" chart
    rm -rf "$HANDOFF_TEST_DIR/pull-src"
  else
    mkdir -p "$HANDOFF_TEST_DIR/pull-src/empty"
    printf 'apiVersion: v2\nname: empty\nversion: 0.1.0\n' > "$HANDOFF_TEST_DIR/pull-src/empty/Chart.yaml"
    tar -czf "$pull_dest/empty-0.1.0.tgz" -C "$HANDOFF_TEST_DIR/pull-src" empty
    rm -rf "$HANDOFF_TEST_DIR/pull-src"
  fi
  exit
fi
[[ -s lease/manifest ]] || exit 2
printf 'helm %s\n' "$1" >> events
printf '%s\n' "$@" > helm-args
sed -n 's/^  holderIdentity: "\(.*\)"$/\1/p' lease/manifest > helm-holder
if [[ ${REPLACE_HOLDER:-0} == 1 ]]; then
  printf 'spec:\n  holderIdentity: "replacement-holder"\n' > lease/manifest
fi
if [[ ${BLOCK_HELM:-0} == 1 ]]; then
  touch helm-started
  for (( i=0; i<3000; i++ )); do
    [[ ! -f helm-continue ]] || break
    sleep 0.02
  done
  [[ -f helm-continue && -s lease/manifest ]] || exit 2
fi
exit "${HELM_STATUS:-0}"
STUB
chmod +x "$KUBECTL" "$HELM"
target=(--kube-context target-cluster)
namespace=handoff-test
release=team.prod
chart="$root/charts/busbar"
printf '%s\n' '{"items":[]}' > "$work/resources"

run_handoff() {
  local operation=$1 destination=$2
  shift 2
  EXPECTED_OPERATION=$operation "$root/scripts/handoff-$operation.sh" \
    "${target[@]}" "$namespace" "$release" "$destination" "$@"
}

expect_events() {
  printf '%s\n' "$@" > "$work/expected"
  diff -u "$work/expected" "$work/events"
}

namespace=true EXPECTED_NAMESPACE=true run_handoff rollback 7
expect_events 'create rollback' preflight 'helm rollback' 'get lease' delete
printf '%s\n' create get delete | diff -u - "$work/permissions"

mkdir "$work/legacy"
printf '%s\n' '{"properties":{"governance":{"additionalProperties":false,"properties":{"enabled":{"type":"boolean"}}}}}' > "$work/legacy/values.schema.json"
printf '%s\n' 'governance: {handoffHolder: ""}' > "$work/legacy/values.yaml"
tar -czf "$work/legacy.tgz" -C "$work" legacy
tar -czf "$work/current.tar.gz" -C "$root/charts" busbar
for destination in "$work/legacy" "$work/legacy.tgz" "$work/current.tar.gz"; do
  rm -f "$work/events" "$work/pull-args"
  PULL_ERROR=1 run_handoff upgrade "$destination"
  expect_events 'create upgrade' preflight 'helm upgrade' 'get lease' delete
  [[ ! -e $work/lease && ! -e $work/pull-args ]] || exit 1
  if [[ $destination == "$work/current.tar.gz" ]]; then
    grep -Fxq "governance.handoffHolder=$(cat "$work/helm-holder")" "$work/helm-args"
  elif grep -Fq governance.handoffHolder "$work/helm-args"; then
    echo "holder injected into legacy chart $destination" >&2
    exit 1
  fi
done

chart_flags=(--repo https://charts.example --version=0.2.10 --devel --ca-file 'custom ca'
  --cert-file=cert --key-file key --insecure-skip-tls-verify --plain-http=true
  --username user --password=secret --pass-credentials --verify --keyring ring
  --prov --registry-config=registry --repository-config config --repository-cache=cache)
for destination in repo/busbar oci://charts.example/busbar; do
  rm -f "$work/events" "$work/pull-args"
  PULL_CHART="$work/current.tar.gz" \
    run_handoff upgrade "$destination" "${chart_flags[@]}" --wait --timeout 2m
  awk 'NR == 3 && $0 == "--destination" { skip = 1; next } skip { skip = 0; next } { print }' "$work/pull-args" |
    diff -u <(printf '%s\n' pull "$destination" "${chart_flags[@]}") -
  grep -Fxq "governance.handoffHolder=$(cat "$work/helm-holder")" "$work/helm-args"
  grep -Eq '^/.+\.(tgz|tar\.gz)$' "$work/helm-args"
  expect_events 'create upgrade' preflight 'helm upgrade' 'get lease' delete
done
rm -f "$work/events"
mkdir -p "$work/bad-schema"
printf '{not json' > "$work/bad-schema/values.schema.json"
status=0
output=$(run_handoff upgrade "$work/bad-schema" 2>&1) || status=$?
[[ $status == 1 && $output == *'could not inspect'* && ! -e $work/events && ! -e $work/lease ]] || exit 1

# A valid boolean subschema must not hide the holder declared by the root chart.
rm -f "$work/events" "$work/helm-args"
mkdir -p "$work/bool-schema"
printf '%s\n' '{"properties":{"governance":{"properties":{"handoffHolder":{"type":"string"}}},"sub":{"properties":{"governance":true}}}}' > "$work/bool-schema/values.schema.json"
run_handoff upgrade "$work/bool-schema"
grep -Fxq "governance.handoffHolder=$(cat "$work/helm-holder")" "$work/helm-args" || {
  echo "holder missing for chart with a boolean governance subschema" >&2
  exit 1
}

# An unexpected inspection failure must stop the upgrade, not read as an unsupported chart.
rm -f "$work/events"
mkdir -p "$work/unreadable"
printf '%s\n' 'governance: {handoffHolder: ""}' > "$work/unreadable/values.yaml"
chmod 000 "$work/unreadable/values.yaml"
status=0
output=$(run_handoff upgrade "$work/unreadable" 2>&1) || status=$?
[[ $status == 1 && $output == *'could not inspect'* && ! -e $work/events && ! -e $work/lease ]] || {
  echo "unreadable chart values did not stop the upgrade (exit $status): $output" >&2
  exit 1
}

rm -f "$work/events"
run_handoff upgrade repo/empty
expect_events 'create upgrade' preflight 'helm upgrade' 'get lease' delete
if grep -Fq governance.handoffHolder "$work/helm-args"; then
  echo "holder injected into chart with empty values" >&2
  exit 1
fi
rm -f "$work/events"
status=0
output=$(PULL_ERROR=1 run_handoff upgrade repo/missing 2>&1) || status=$?
[[ $status == 1 && $output == *'could not inspect'* && ! -e $work/events && ! -e $work/lease ]] || exit 1

# A denied Lease permission must clean up the chart pulled for inspection.
rm -f "$work/pull-args"
status=0
output=$(TMPDIR="$work" DENIED_VERB=delete run_handoff upgrade repo/empty 2>&1) || status=$?
[[ $status == 1 && $output == *"grant 'delete' on leases.coordination.k8s.io"* && ! -e $work/events ]] || exit 1
pull_dir=$(sed -n '4p' "$work/pull-args")
[[ -n $pull_dir && ! -e $pull_dir ]] || { echo "permission denial left chart directory: $pull_dir" >&2; exit 1; }

for operation in rollback upgrade; do
  destination=$chart
  extra_args=(--wait --timeout 2m)
  [[ $operation != rollback ]] || destination=7
  if [[ $operation == upgrade ]]; then
    extra_args+=(--set-string governance.handoffHolder=caller --set-literal governance.handoffHolder=caller)
  fi
  for with_config in 0 1; do
    rm -f "$work/events"
    target=(--kube-context target-cluster)
    if [[ $with_config == 1 ]]; then
      target+=(--kubeconfig "$TARGET_KUBECONFIG")
      KUBECTL_REQUEST_TIMEOUT=45s EXPECTED_REQUEST_TIMEOUT=45s REQUIRE_KUBECONFIG=1 \
        run_handoff "$operation" "$destination" "${extra_args[@]}"
    else
      run_handoff "$operation" "$destination" "${extra_args[@]}"
    fi
    expect_events "create $operation" preflight "helm $operation" 'get lease' delete
    [[ ! -e $work/lease ]] || exit 1
    printf '%s\n' "$operation" "$release" "$destination" --namespace "$namespace" \
      "${target[@]}" "${extra_args[@]}" > "$work/expected"
    if [[ $operation == upgrade ]]; then
      read -r holder_id < "$work/helm-holder"
      [[ $holder_id == upgrade-* ]] || exit 1
      printf '%s\n' --set-literal "governance.handoffHolder=$holder_id" \
        --set-string "governance.handoffHolder=$holder_id" >> "$work/expected"
    fi
    diff -u "$work/expected" "$work/helm-args"
  done

  target=(--kube-context target-cluster)
  for verb in create get delete; do
    rm -f "$work/events"
    status=0
    output=$(DENIED_VERB=$verb run_handoff "$operation" "$destination" 2>&1) || status=$?
    [[ $status == 1 && $output == *"grant '$verb' on leases.coordination.k8s.io in namespace '$namespace'"* &&
       ! -e $work/events && ! -e $work/lease ]] || exit 1
  done
  rm -f "$work/events" "$work/helm-args"
  printf '%s\n' '{"items":[{"kind":"Pod","metadata":{"name":"terminating","labels":{"app.kubernetes.io/name":"busbar"}}}]}' > "$work/resources"
  status=0
  output=$(run_handoff "$operation" "$destination" 2>&1) || status=$?
  [[ $status == 1 && $output == *Pod/terminating* && ! -e $work/helm-args && ! -e $work/lease ]] || exit 1
  expect_events "create $operation" preflight 'get lease' delete
  printf '%s\n' '{"items":[]}' > "$work/resources"

  rm -f "$work/events"
  status=0
  HELM_STATUS=19 run_handoff "$operation" "$destination" || status=$?
  [[ $status == 19 && ! -e $work/lease ]] || exit 1
  expect_events "create $operation" preflight "helm $operation" 'get lease' delete

  rm -f "$work/events"
  status=0
  output=$(HELM_STATUS=19 DELETE_ERROR=1 run_handoff "$operation" "$destination" 2>&1) || status=$?
  holder_id=$(sed -n 's/^  holderIdentity: "\(.*\)"$/\1/p' "$work/lease/manifest")
  [[ $status == 19 && -n $holder_id &&
     $output == *"could not delete Lease 'handoff-team.prod'"*"holder '$holder_id'"* ]] || exit 1
  expect_events "create $operation" preflight "helm $operation" 'get lease' delete
  rm -r "$work/lease"

  rm -f "$work/events" "$work/transient-get"
  status=0
  output=$(CREATE_RESPONSE_LOST=1 GET_ERROR_ONCE=1 HANDOFF_RECONCILE_INTERVAL=0 \
    run_handoff "$operation" "$destination" 2>&1) || status=$?
  [[ $status == 1 && $output == *'Lease create response lost'*'Lease GET failed temporarily'*'releasing the confirmed Lease'* &&
     ! -e $work/lease ]] || exit 1
  expect_events "create $operation" 'get lease' 'get lease' delete

  rm -f "$work/events"
  status=0
  output=$(CREATE_RESPONSE_LOST=1 GET_ERROR=1 HANDOFF_RECONCILE_ATTEMPTS=3 HANDOFF_RECONCILE_INTERVAL=0 \
    run_handoff "$operation" "$destination" 2>&1) || status=$?
  holder_id=$(sed -n 's/^  holderIdentity: "\(.*\)"$/\1/p' "$work/lease/manifest")
  [[ $status == 1 && -n $holder_id &&
     $output == *"could not confirm ownership of Lease '$namespace/handoff-team.prod' after 3 attempts"*"'$holder_id'"* ]] || exit 1
  expect_events "create $operation" 'get lease' 'get lease' 'get lease'
  rm -r "$work/lease"

  for failure in GET_ERROR REPLACE_HOLDER DELETE_ERROR REPLACE_ON_DELETE; do
    rm -f "$work/events"
    status=0
    output=$(env "$failure=1" EXPECTED_OPERATION="$operation" "$root/scripts/handoff-$operation.sh" \
      "${target[@]}" "$namespace" "$release" "$destination" 2>&1) || status=$?
    holder_id=$(cat "$work/helm-holder")
    [[ $status == 1 && -s $work/lease/manifest &&
       $output == *"Lease 'handoff-team.prod' in namespace '$namespace'"*"context 'target-cluster', holder '$holder_id'"*'Check the Lease manually'* ]] || exit 1
    if [[ $failure == GET_ERROR || $failure == REPLACE_HOLDER ]]; then
      [[ $output == *'could not confirm ownership'* ]] || exit 1
      expect_events "create $operation" preflight "helm $operation" 'get lease'
    else
      [[ $output == *'could not delete'* ]] || exit 1
      expect_events "create $operation" preflight "helm $operation" 'get lease' delete
    fi
    if [[ $failure == REPLACE_* ]]; then
      grep -Fq 'holderIdentity: "replacement-holder"' "$work/lease/manifest"
    fi
    rm -r "$work/lease"
  done
done

# Keep rollback in Helm while upgrade attempts the same atomic create.
rm -f "$work/events"
BLOCK_HELM=1 EXPECTED_OPERATION=rollback "$root/scripts/handoff-rollback.sh" \
  "${target[@]}" "$namespace" "$release" 7 &
first=$!
for (( i=0; i<3000; i++ )); do
  [[ ! -f $work/helm-started ]] || break
  sleep 0.02
done
[[ -f $work/helm-started ]] || exit 1
cp "$work/lease/manifest" "$work/first-lease"
status=0
output=$(run_handoff upgrade "$chart" 2>&1) || status=$?
holder_id=$(sed -n 's/^  holderIdentity: "\(.*\)"$/\1/p' "$work/rejected-lease")
[[ $status == 1 && -n $holder_id && $output == *AlreadyExists* &&
   $output == *'could not acquire Lease'*"holder '$holder_id'"* ]] || exit 1
expect_events 'create rollback' preflight 'helm rollback' 'create upgrade' 'get lease'
cmp "$work/first-lease" "$work/lease/manifest"
kill -TERM "$first"
touch "$work/helm-continue"
status=0
wait "$first" || status=$?
[[ $status == 143 && ! -e $work/lease ]] || exit 1
expect_events 'create rollback' preflight 'helm rollback' 'create upgrade' 'get lease' 'get lease' delete

rm -f "$work/events"
expect_invalid() {
  local status=0
  run_handoff "$@" >/dev/null 2>&1 || status=$?
  [[ $status == 2 && ! -e $work/events ]] || exit 1
}
for operation in rollback upgrade; do
  destination=$chart
  [[ $operation != rollback ]] || destination=7
  for flag in --namespace --namespace=other -n -nother -inother --kube-context --kubeconfig=other --kube-token=token --dry-run --dry-run=client --dry-run=server; do
    expect_invalid "$operation" "$destination" "$flag" other
  done
  HELM_KUBEAPISERVER=https://elsewhere.invalid expect_invalid "$operation" "$destination"
done
# Option terminator: holder flags must be placed before `--`.
rm -f "$work/events" "$work/helm-args"
run_handoff upgrade "$chart" --wait --
holder_id=$(cat "$work/helm-holder")
[[ -n $holder_id && ! -e $work/lease ]] || exit 1
expected_terminator=$'--wait\n--set-literal\ngovernance.handoffHolder='"$holder_id"$'\n--set-string\ngovernance.handoffHolder='"$holder_id"$'\n--'
actual_tail=$(tail -n 6 "$work/helm-args")
[[ $actual_tail == "$expected_terminator" ]] || exit 1
rm -f "$work/events" "$work/helm-args"
for revision in 0 abc --flag; do
  expect_invalid rollback "$revision"
done
namespace=invalid.namespace expect_invalid rollback 7
release=team..prod expect_invalid rollback 7

# 1. Crafted archive member starting with '-' must be rejected before Lease creation or preflight.
rm -f "$work/events"
mkdir -p "$work/evil-dir"
printf '%s\n' '{}' > "$work/evil-dir/values.schema.json"
tar -czf "$work/crafted.tgz" -C "$work/evil-dir" -- --checkpoint=1 values.schema.json 2>/dev/null || {
  # On bsdtar where --checkpoint=1 doesn't exist as a file, create the literal file starting with '-'
  printf '%s\n' '{}' > "$work/evil-dir/-crafted"
  (cd "$work/evil-dir" && mkdir -p -- -evil && cp values.schema.json ./-evil/values.schema.json && tar -czf "$work/crafted.tgz" -- -evil/values.schema.json)
}
status=0
run_handoff upgrade "$work/crafted.tgz" >/dev/null 2>&1 || status=$?
[[ $status != 0 && ! -e $work/events ]] || exit 1

# 2. Umbrella chart subchart alias prefix detection (schema, bundled dependencies, anchors, multi-alias).
rm -f "$work/events" "$work/helm-args"
mkdir -p "$work/umbrella"
printf '%s\n' '{"properties":{"mybusbar":{"properties":{"governance":{"properties":{"handoffHolder":{"type":"string"}}}}}}}' > "$work/umbrella/values.schema.json"
run_handoff upgrade "$work/umbrella"
holder_id=$(cat "$work/helm-holder")
grep -Fxq "mybusbar.governance.handoffHolder=$holder_id" "$work/helm-args"

rm -f "$work/events" "$work/helm-args"
mkdir -p "$work/umbrella-deps/charts/busbar"
cat > "$work/umbrella-deps/Chart.yaml" <<'YAML'
apiVersion: v2
name: umbrella-deps
version: 0.1.0
dependencies:
  - name: busbar
    alias: busbar-a
    version: 0.4.0
    repository: file://./charts/busbar
  - name: busbar
    alias: busbar-b
    version: 0.4.0
    repository: file://./charts/busbar
YAML
cp "$chart/values.schema.json" "$work/umbrella-deps/charts/busbar/values.schema.json"
run_handoff upgrade "$work/umbrella-deps"
holder_id=$(cat "$work/helm-holder")
grep -Fxq "busbar-a.governance.handoffHolder=$holder_id" "$work/helm-args"
grep -Fxq "busbar-b.governance.handoffHolder=$holder_id" "$work/helm-args"

# Packaged umbrella with unpacked subchart directory (inspect_local_chart tar + unpacked subchart).
tar -czf "$work/umbrella-deps-unpacked.tgz" -C "$work" umbrella-deps
rm -f "$work/events" "$work/helm-args"
run_handoff upgrade "$work/umbrella-deps-unpacked.tgz"
holder_id=$(cat "$work/helm-holder")
grep -Fxq "busbar-a.governance.handoffHolder=$holder_id" "$work/helm-args"
grep -Fxq "busbar-b.governance.handoffHolder=$holder_id" "$work/helm-args"

# A root holder must share the Lease identity with both dependency aliases.
for root_file in values.schema.json values.yaml; do
  cp "$chart/$root_file" "$work/umbrella-deps/$root_file"
  run_handoff upgrade "$work/umbrella-deps"
  holder_id=$(cat "$work/helm-holder")
  grep -Fxq "governance.handoffHolder=$holder_id" "$work/helm-args"
  grep -Fxq "busbar-a.governance.handoffHolder=$holder_id" "$work/helm-args"
  grep -Fxq "busbar-b.governance.handoffHolder=$holder_id" "$work/helm-args"
  rm "$work/umbrella-deps/$root_file"
done

# Umbrella with nested .tgz dependencies, distractor archives (gateway-helm, busbar-ui),
# unquoted :9090 YAML scalar, and non-ASCII UTF-8 schema description (checked locally, packaged, and via remote helm pull).
mkdir -p "$work/umbrella-nested/charts"
cat > "$work/umbrella-nested/Chart.yaml" <<'YAML'
apiVersion: v2
name: umbrella-nested
version: 0.1.0
dependencies:
  - name: busbar
    alias: gateway
    version: 0.4.0
    repository: file://./charts/busbar
  - name: busbar
    alias: busbar-b
    version: 0.4.0
    repository: file://./charts/busbar
  - name: metrics
    version: 0.1.0
    repository: file://./charts/metrics
  - name: ui
    version: 0.1.0
    repository: file://./charts/ui
YAML
mkdir -p "$work/sub-pkg/gateway-helm" "$work/sub-pkg/busbar-ui" "$work/sub-pkg/metrics" "$work/sub-pkg/ui"
printf 'apiVersion: v2\nname: gateway-helm\nversion: 1.2.0\n' > "$work/sub-pkg/gateway-helm/Chart.yaml"
printf 'enabled: true\n' > "$work/sub-pkg/gateway-helm/values.yaml"
tar -czf "$work/umbrella-nested/charts/gateway-helm-1.2.0.tgz" -C "$work/sub-pkg" gateway-helm
printf 'apiVersion: v2\nname: busbar-ui\nversion: 1.0.0\n' > "$work/sub-pkg/busbar-ui/Chart.yaml"
printf 'enabled: true\n' > "$work/sub-pkg/busbar-ui/values.yaml"
tar -czf "$work/umbrella-nested/charts/busbar-ui-1.0.0.tgz" -C "$work/sub-pkg" busbar-ui
printf 'apiVersion: v2\nname: metrics\nversion: 0.1.0\n' > "$work/sub-pkg/metrics/Chart.yaml"
printf 'metricsAddr: :9090\n' > "$work/sub-pkg/metrics/values.yaml"
tar -czf "$work/umbrella-nested/charts/metrics-0.1.0.tgz" -C "$work/sub-pkg" metrics
printf 'apiVersion: v2\nname: ui\nversion: 0.1.0\n' > "$work/sub-pkg/ui/Chart.yaml"
printf '{"type":"object","description":"caf\xc3\xa9 \xe2\x80\x94 test"}\n' > "$work/sub-pkg/ui/values.schema.json"
tar -czf "$work/umbrella-nested/charts/ui-0.1.0.tgz" -C "$work/sub-pkg" ui
cp "$work/current.tar.gz" "$work/umbrella-nested/charts/busbar-0.4.0.tgz"
tar -czf "$work/umbrella-nested.tgz" -C "$work" umbrella-nested

for nested_dest in "$work/umbrella-nested" "$work/umbrella-nested.tgz"; do
  rm -f "$work/events" "$work/helm-args"
  run_handoff upgrade "$nested_dest"
  holder_id=$(cat "$work/helm-holder")
  grep -Fxq "gateway.governance.handoffHolder=$holder_id" "$work/helm-args"
  grep -Fxq "busbar-b.governance.handoffHolder=$holder_id" "$work/helm-args"
done

rm -f "$work/events" "$work/helm-args"
PULL_CHART="$work/umbrella-nested.tgz" run_handoff upgrade oci://registry.example/umbrella-nested
holder_id=$(cat "$work/helm-holder")
grep -Fxq "gateway.governance.handoffHolder=$holder_id" "$work/helm-args"
grep -Fxq "busbar-b.governance.handoffHolder=$holder_id" "$work/helm-args"

rm -f "$work/events" "$work/helm-args"
PULL_VALUES=$'common: &r\n  cpu: 1\nmybusbar:\n  resources: *r\n  governance:\n    handoffHolder: ""\n' run_handoff upgrade oci://registry.example/umbrella
holder_id=$(cat "$work/helm-holder")
grep -Fxq "mybusbar.governance.handoffHolder=$holder_id" "$work/helm-args"

# 3. --name <chart-name> and --chart-name <chart-name> forwarding to preflight.
for op in upgrade rollback; do
  dest=$chart
  [[ $op != rollback ]] || dest=7
  rm -f "$work/events"
  status=0
  "$root/scripts/handoff-$op.sh" "${target[@]}" --name 'bad name!' "$namespace" "$release" "$dest" >/dev/null 2>&1 || status=$?
  [[ $status == 2 && ! -e $work/events ]] || exit 1
  status=0
  "$root/scripts/handoff-$op.sh" "${target[@]}" --chart-name 'bad name!' "$namespace" "$release" "$dest" >/dev/null 2>&1 || status=$?
  [[ $status == 2 && ! -e $work/events ]] || exit 1

  cat > "$work/resources" <<'JSON'
{"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"custom-0","labels":{"app.kubernetes.io/name":"custom"}}}]}
JSON
  rm -f "$work/events"
  status=0
  EXPECTED_OPERATION=$op "$root/scripts/handoff-$op.sh" "${target[@]}" --name custom "$namespace" "$release" "$dest" >/dev/null 2>&1 || status=$?
  [[ $status == 1 ]] || exit 1
  expect_events "create $op" preflight 'get lease' delete

  cat > "$work/resources" <<'JSON'
{"items":[{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"team-gateway","labels":{"helm.sh/chart":"gateway-0.4.0","app.kubernetes.io/name":"gateway"}}}]}
JSON
  rm -f "$work/events"
  status=0
  output=$(EXPECTED_OPERATION=$op "$root/scripts/handoff-$op.sh" "${target[@]}" --chart-name gateway "$namespace" "$release" "$dest" 2>&1) || status=$?
  [[ $status == 1 && $output == *Deployment/team-gateway* ]] || exit 1
  expect_events "create $op" preflight 'get lease' delete
done

# Unrecognized busbar.dev/chart without --name/--chart-name must fail closed on rollback/upgrade.
cat > "$work/resources" <<'JSON'
{"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"team-gateway-0","labels":{"busbar.dev/component":"workload","busbar.dev/chart":"gateway","helm.sh/chart":"gateway-0.4.0","app.kubernetes.io/name":"gateway"}}}]}
JSON
rm -f "$work/events"
status=0
output=$(EXPECTED_OPERATION=rollback "$root/scripts/handoff-rollback.sh" "${target[@]}" "$namespace" "$release" 7 2>&1) || status=$?
[[ $status == 1 && $output == *Pod/team-gateway-0* ]] || exit 1
expect_events 'create rollback' preflight 'get lease' delete

cat > "$work/resources" <<'JSON'
{"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"team-busbar-a-0","labels":{"busbar.dev/component":"workload","busbar.dev/chart":"busbar-a","helm.sh/chart":"busbar-0.4.0","app.kubernetes.io/name":"busbar-a"}}}]}
JSON
rm -f "$work/events"
EXPECTED_OPERATION=upgrade "$root/scripts/handoff-upgrade.sh" "${target[@]}" --name busbar-b "$namespace" "$release" "$chart"
expect_events 'create upgrade' preflight 'helm upgrade' 'get lease' delete
printf '%s\n' '{"items":[]}' > "$work/resources"

# 4. Ctrl-C during reconcile sleep still prints Lease ownership guidance and exits with signal status.
rm -f "$work/events" "$work/reconcile-out"
CREATE_RESPONSE_LOST=1 GET_ERROR=1 HANDOFF_RECONCILE_ATTEMPTS=4 HANDOFF_RECONCILE_INTERVAL=5 \
  EXPECTED_OPERATION=upgrade python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
  "$root/scripts/handoff-upgrade.sh" "${target[@]}" "$namespace" "$release" "$chart" >"$work/reconcile-out" 2>&1 &
rec_pid=$!
for (( i=0; i<3000; i++ )); do
  [[ -s $work/events ]] && grep -Fq 'get lease' "$work/events" && break
  sleep 0.02
done
if ! grep -Fq 'get lease' "$work/events" 2>/dev/null; then
  echo "handoff reconcile test: timed out waiting for first get lease event" >&2
  kill -KILL "$rec_pid" 2>/dev/null || true
  wait "$rec_pid" 2>/dev/null || true
  exit 1
fi
sleep 0.1
kill -INT "$rec_pid"
status=0
wait "$rec_pid" || status=$?
output=$(cat "$work/reconcile-out")
[[ $status == 130 && $output == *'could not confirm ownership of Lease'* ]] || exit 1
rm -rf "$work/lease"

# 5. Preflight catches outgoing unaliased pods with busbar.dev/chart=busbar even when --name is changed to a new nameOverride.
mkdir -p "$work/lease"
printf 'spec:\n  holderIdentity: test\n' > "$work/lease/manifest"
cat > "$work/resources" <<'JSON'
{"items":[{"apiVersion":"v1","kind":"Pod","metadata":{"name":"gw-0","labels":{"busbar.dev/component":"workload","busbar.dev/chart":"busbar","app.kubernetes.io/name":"gw"}}}]}
JSON
status=0
output=$("$root/scripts/handoff-preflight.sh" "${target[@]}" --name gateway "$namespace" "$release" 2>&1) || status=$?
[[ $status == 1 && $output == *Pod/gw-0* ]] || { echo "preflight missed outgoing pod with busbar.dev/chart=busbar under new --name: $output" >&2; exit 1; }
rm -rf "$work/lease"
printf '%s\n' '{"items":[]}' > "$work/resources"

# 6. Signal arriving during kubectl create still runs at least one get_lease and cleans up an owned Lease.
rm -f "$work/events" "$work/create-int-out"
CREATE_RESPONSE_LOST=1 CREATE_HOLD_FILE="$work/create-hold" HANDOFF_RECONCILE_ATTEMPTS=4 HANDOFF_RECONCILE_INTERVAL=5 \
  EXPECTED_OPERATION=upgrade python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp(sys.argv[1], sys.argv[1:])' \
  "$root/scripts/handoff-upgrade.sh" "${target[@]}" "$namespace" "$release" "$chart" >"$work/create-int-out" 2>&1 &
int_pid=$!
for (( i=0; i<3000; i++ )); do
  [[ -s $work/events ]] && grep -Fq 'create upgrade' "$work/events" && break
  sleep 0.02
done
if ! grep -Fq 'create upgrade' "$work/events" 2>/dev/null; then
  echo "handoff create-interrupt test: timed out waiting for create event" >&2
  kill -KILL "$int_pid" 2>/dev/null || true
  wait "$int_pid" 2>/dev/null || true
  exit 1
fi
kill -INT "$int_pid"
: > "$work/create-hold"
status=0
wait "$int_pid" || status=$?
[[ $status == 130 ]] || { echo "expected exit 130 on create interrupt, got $status: $(cat "$work/create-int-out")" >&2; exit 1; }
grep -Fq 'get lease' "$work/events" || { echo "create interrupt skipped get_lease reconciliation" >&2; exit 1; }
grep -Fq 'delete' "$work/events" || { echo "create interrupt orphaned persisted Lease" >&2; exit 1; }
[[ ! -e $work/lease ]] || { echo "Lease file still present after create-interrupt cleanup" >&2; exit 1; }
rm -f "$work/create-hold"

echo "Handoff operation tests passed"
