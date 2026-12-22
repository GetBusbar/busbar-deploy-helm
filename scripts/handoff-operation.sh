#!/usr/bin/env bash
set -euo pipefail

operation=${1:-}
script_dir=$(dirname "$0")

usage() {
  local destination='<chart>'
  [[ $operation != rollback ]] || destination='<revision>'
  echo "Usage: handoff-$operation.sh --kube-context <context> [--kubeconfig <path>] [--name <app-name>] [--chart-name <chart-name>] <namespace> <release-name> $destination [extra helm $operation args...]" >&2
  exit 2
}

[[ $operation == upgrade || $operation == rollback ]] || exit 2
shift
[[ ${1:-} == --kube-context && -n ${2:-} && $2 != --* ]] || usage
target=(--kube-context "$2")
kube_args=(--context "$2")
shift 2
if [[ ${1:-} == --kubeconfig ]]; then
  [[ -n ${2:-} && $2 != --* ]] || usage
  target+=(--kubeconfig "$2")
  kube_args+=(--kubeconfig "$2")
  shift 2
fi
app_name=
chart_name=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)
      [[ -n ${2:-} && $2 != --* ]] || usage
      app_name=$2
      shift 2
      ;;
    --chart-name)
      [[ -n ${2:-} && $2 != --* ]] || usage
      chart_name=$2
      shift 2
      ;;
    *)
      break
      ;;
  esac
done
[[ $# -ge 3 && -n $3 && $3 != -* ]] || usage
if [[ $operation == rollback && ! $3 =~ ^[1-9][0-9]*$ ]]; then
  usage
fi
namespace=$1 release=$2 destination=$3
shift 3

# Preserve the cluster and namespace checked by preflight and refuse dry runs
# before writing a live Lease.
seen_terminator=0
for arg in "$@"; do
  if [[ $arg == -- ]]; then
    seen_terminator=1
    continue
  fi
  case "$arg" in
    --namespace|--namespace=*|-n*|-i*n*|--kube*)
      echo "handoff $operation: supply the Kubernetes target before the namespace" >&2
      exit 2 ;;
    --dry-run|--dry-run=*)
      if [[ $seen_terminator == 0 ]]; then
        echo "handoff $operation: --dry-run is not supported because handoff acquires a live Lease; run 'helm $operation --dry-run' directly after handoff-preflight.sh" >&2
        exit 2
      fi ;;
  esac
done
if [[ -n ${HELM_KUBEAPISERVER:-} ]]; then
  echo "handoff $operation: select the API server through the kubeconfig context" >&2
  exit 2
fi

export LC_ALL=C
if [[ -n $app_name ]] && ! [[ ${#app_name} -le 63 && $app_name =~ ^[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$ ]]; then
  echo "handoff $operation: invalid chart name '$app_name'" >&2
  exit 2
fi
if [[ -n $chart_name ]] && ! [[ ${#chart_name} -le 63 && $chart_name =~ ^[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$ ]]; then
  echo "handoff $operation: invalid chart name '$chart_name'" >&2
  exit 2
fi
label='[a-z0-9]([a-z0-9-]*[a-z0-9])?'
if ! [[ ${#namespace} -le 63 && $namespace =~ ^$label$ && ${#release} -le 53 && $release =~ ^$label(\.$label)*$ ]]; then
  echo "handoff $operation: invalid namespace '$namespace' or release name '$release'" >&2
  exit 2
fi

kubectl_bin=${KUBECTL:-kubectl}
helm_bin=${HELM:-helm}
for tool in jq "$kubectl_bin" "$helm_bin"; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "handoff $operation: required tool '$tool' not found on PATH" >&2
    exit 1
  fi
done
request_timeout=${KUBECTL_REQUEST_TIMEOUT:-30s}
[[ $request_timeout =~ ^[1-9][0-9]*[smh]$ ]] || request_timeout=30s
reconcile_attempts=${HANDOFF_RECONCILE_ATTEMPTS:-5}
reconcile_interval=${HANDOFF_RECONCILE_INTERVAL:-1}
if ! [[ $reconcile_attempts =~ ^([1-9]|10)$ && $reconcile_interval =~ ^([0-9]|10)$ ]]; then
  echo "handoff $operation: HANDOFF_RECONCILE_ATTEMPTS must be 1..10 and HANDOFF_RECONCILE_INTERVAL must be 0..10 seconds" >&2
  exit 2
fi
kube_args+=(--namespace "$namespace" "--request-timeout=$request_timeout")
lease="handoff-$release"
holder_id="$operation-$$-$RANDOM-$RANDOM"
acquired=0
reconciled_delete_options=
interrupted=0
install_destination=$destination
PULLED_DIR=

handoff_holder_prefixes=()
chart_supports_handoff_holder() {
  local arg=""
  local -a chart_flags=()
  handoff_holder_prefixes=()

  if ! command -v ruby >/dev/null 2>&1; then
    echo "handoff $operation: required tool 'ruby' not found on PATH (needed to inspect chart values)" >&2
    exit 1
  fi

  inspect_local_chart() {
    local target=$1
    local out=
    local inspect_rc=0
    # Ruby exits 1 on an uncaught exception, so status 3 is the explicit "unsupported" answer.
    out=$(ruby -Eutf-8:utf-8 -ryaml -rdate -rjson -rtempfile -e '
      target = ARGV[0]
      parse_json = lambda do |bytes|
        begin
          JSON.parse(bytes.dup.force_encoding(Encoding::UTF_8))
        rescue JSON::ParserError => e
          warn "handoff: malformed chart schema JSON: #{e.message}"
          exit 2
        end
      end
      parse_yaml = lambda do |bytes|
        begin
          YAML.safe_load(bytes.dup.force_encoding(Encoding::UTF_8), permitted_classes: [Date, Time, Symbol], aliases: true)
        rescue Psych::Exception => e
          warn "handoff: malformed chart YAML: #{e.message}"
          exit 2
        end
      end
      # JSON Schema allows boolean subschemas, so stop at any level that is not a mapping.
      declares_holder = lambda do |node|
        %w[properties governance properties handoffHolder].each do |level|
          return false unless node.is_a?(Hash)
          node = node[level]
        end
        node ? true : false
      end
      tar_list = lambda do |archive|
        out = IO.popen(["tar", "-tzf", archive], "rb", &:read)
        exit 2 unless $?.success?
        members = out.lines.map { |l| l.chomp.force_encoding(Encoding::UTF_8) }
        exit 2 if members.any? { |m| m.start_with?("-") }
        members
      end
      tar_read = lambda do |archive, member|
        bytes = IO.popen(["tar", "-xOzf", archive, "--", member], "rb", &:read)
        exit 2 unless $?.success?
        bytes
      end
      read_dep_from_archive = lambda do |archive_path|
        members = tar_list.call(archive_path)
        chart_m = members.find { |m| m =~ /\A(\.\/)?[^\/]+\/Chart\.yaml\z/ }
        next nil unless chart_m
        sub_chart = parse_yaml.call(tar_read.call(archive_path, chart_m))
        next nil unless sub_chart.is_a?(Hash)
        sm = members.find { |m| m =~ /\A(\.\/)?[^\/]+\/values\.schema\.json\z/ }
        vm = members.find { |m| m =~ /\A(\.\/)?[^\/]+\/values\.yaml\z/ }
        [
          sub_chart["name"],
          sm ? tar_read.call(archive_path, sm) : nil,
          vm ? tar_read.call(archive_path, vm) : nil
        ]
      end
      find_archive_and_read = lambda do |candidates, dep_name, key, materialize|
        patterns = [dep_name, key].uniq.map { |n| /\A#{Regexp.escape(n)}-v?\d.*\.(tgz|tar\.gz)\z/ }
        patterns.each do |pat|
          candidates.select { |base, _ref| base =~ pat }.sort_by { |base, _ref| base }.each do |_base, ref|
            info = materialize.call(ref) do |tgz_path|
              read_dep_from_archive.call(tgz_path)
            end
            next unless info && info[0] == dep_name
            return [info[1], info[2]]
          end
        end
        nil
      end

      schema = nil
      vals = nil
      raw_chart = nil
      dep_reader = nil

      if File.directory?(target)
        sp = File.join(target, "values.schema.json")
        vp = File.join(target, "values.yaml")
        cp = File.join(target, "Chart.yaml")
        schema = File.binread(sp) if File.file?(sp)
        vals = File.binread(vp) if File.file?(vp)
        raw_chart = File.binread(cp) if File.file?(cp)
        dep_reader = lambda do |dep_name, key|
          sub_dir = [key, dep_name].uniq.map { |n| File.join(target, "charts", n) }.find do |d|
            next false unless File.directory?(d)
            d_chart = File.join(d, "Chart.yaml")
            if File.file?(d_chart)
              c = parse_yaml.call(File.binread(d_chart))
              c.is_a?(Hash) && c["name"] == dep_name
            else
              true
            end
          end
          if sub_dir
            dsp = File.join(sub_dir, "values.schema.json")
            dvp = File.join(sub_dir, "values.yaml")
            [
              File.file?(dsp) ? File.binread(dsp) : nil,
              File.file?(dvp) ? File.binread(dvp) : nil
            ]
          else
            charts_dir = File.join(target, "charts")
            if File.directory?(charts_dir)
              cands = Dir.children(charts_dir).map { |f| [f, File.join(charts_dir, f)] }.select { |_f, p| File.file?(p) }
              find_archive_and_read.call(cands, dep_name, key, ->(p, &blk) { blk.call(p) })
            end
          end
        end
      elsif File.file?(target) && (target.end_with?(".tgz") || target.end_with?(".tar.gz"))
        members = tar_list.call(target)
        sm = members.find { |m| m =~ /\A(\.\/)?[^\/]+\/values\.schema\.json\z/ }
        vm = members.find { |m| m =~ /\A(\.\/)?[^\/]+\/values\.yaml\z/ }
        cm = members.find { |m| m =~ /\A(\.\/)?[^\/]+\/Chart\.yaml\z/ }
        schema = tar_read.call(target, sm) if sm
        vals = tar_read.call(target, vm) if vm
        raw_chart = tar_read.call(target, cm) if cm
        prefix = cm ? cm.sub(/Chart\.yaml\z/, "") : (sm ? sm.sub(/values\.schema\.json\z/, "") : (vm ? vm.sub(/values\.yaml\z/, "") : ""))
        dep_reader = lambda do |dep_name, key|
          dsm = nil
          dvm = nil
          [key, dep_name].uniq.each do |n|
            dcm = "#{prefix}charts/#{n}/Chart.yaml"
            if members.include?(dcm)
              c = parse_yaml.call(tar_read.call(target, dcm))
              next unless c.is_a?(Hash) && c["name"] == dep_name
            end
            cand_sm = "#{prefix}charts/#{n}/values.schema.json"
            cand_vm = "#{prefix}charts/#{n}/values.yaml"
            if members.include?(cand_sm) || members.include?(cand_vm)
              dsm = cand_sm if members.include?(cand_sm)
              dvm = cand_vm if members.include?(cand_vm)
              break
            end
          end
          if dsm || dvm
            [
              dsm ? tar_read.call(target, dsm) : nil,
              dvm ? tar_read.call(target, dvm) : nil
            ]
          else
            cands = members.select { |m| m.start_with?("#{prefix}charts/") }
              .map { |m| [m.delete_prefix("#{prefix}charts/"), m] }
              .reject { |base, _m| base.include?("/") || base.empty? }
            find_archive_and_read.call(cands, dep_name, key, lambda do |m, &blk|
              sub_bytes = tar_read.call(target, m)
              Tempfile.create(["subchart", ".tgz"]) do |tf|
                tf.binmode
                tf.write(sub_bytes)
                tf.flush
                blk.call(tf.path)
              end
            end)
          end
        end
      else
        exit 2
      end

      found = []
      if schema
        s = parse_json.call(schema)
        exit 2 unless s.is_a?(Hash)
        found << "top" if declares_holder.call(s)
        props = s["properties"]
        if props.is_a?(Hash)
          props.each do |k, v|
            found << "sub:#{k}" if declares_holder.call(v)
          end
        end
      elsif vals
        y = parse_yaml.call(vals)
        if y.is_a?(Hash)
          found << "top" if y["governance"].is_a?(Hash) && y["governance"].key?("handoffHolder")
          y.each do |k, v|
            found << "sub:#{k}" if v.is_a?(Hash) && v["governance"].is_a?(Hash) && v["governance"].key?("handoffHolder")
          end
        end
      end

      uninspected = false
      if raw_chart
        chart = parse_yaml.call(raw_chart)
        deps = chart.is_a?(Hash) ? chart["dependencies"] : nil
        if deps.is_a?(Array) && !deps.empty?
          deps.each do |dep|
            next unless dep.is_a?(Hash)
            name = dep["name"]
            next unless name.is_a?(String) && !name.empty?
            key = dep["alias"].is_a?(String) && !dep["alias"].empty? ? dep["alias"] : name
            sub_schema, sub_vals = dep_reader.call(name, key)
            if sub_schema
              s = parse_json.call(sub_schema)
              exit 2 unless s.is_a?(Hash)
              found << "sub:#{key}" if declares_holder.call(s)
            elsif sub_vals
              y = parse_yaml.call(sub_vals)
              found << "sub:#{key}" if y.is_a?(Hash) && y["governance"].is_a?(Hash) && y["governance"].key?("handoffHolder")
            else
              uninspected = true
            end
          end
        end
      end

      if !found.empty?
        found.uniq.each { |line| puts line }
        exit 0
      elsif uninspected
        exit 2
      else
        exit 3
      end
    ' "$target") || inspect_rc=$?
    case $inspect_rc in
      0) ;;
      3) return 1 ;;
      *) return 2 ;;
    esac
    if [[ -n $out ]]; then
      while IFS= read -r line; do
        if [[ $line == top ]]; then
          handoff_holder_prefixes+=("")
        elif [[ $line == sub:* ]]; then
          handoff_holder_prefixes+=("${line#sub:}.")
        fi
      done <<< "$out"
      return 0
    fi
    return 2
  }

  local rc=0
  if [[ -d $destination || ( -f $destination && ( $destination == *.tgz || $destination == *.tar.gz ) ) ]]; then
    inspect_local_chart "$destination" || rc=$?
    return "$rc"
  fi

  while (( $# )); do
    arg=$1
    shift
    case "${arg%%=*}" in
      --) break ;;
      --devel|--insecure-skip-tls-verify|--plain-http|--pass-credentials|--pass-credentials-all|--verify|--prov)
        chart_flags+=("$arg") ;;
      --repo|--version|--ca-file|--cert-file|--key-file|--username|--password|--keyring|--registry-config|--repository-config|--repository-cache)
        chart_flags+=("$arg")
        if [[ $arg != *=* ]]; then
          [[ $# -gt 0 ]] || return 2
          chart_flags+=("$1")
          shift
        fi ;;
    esac
  done

  local pull_dir=
  pull_dir=$(mktemp -d) || return 2
  PULLED_DIR=$pull_dir
  if ! "$helm_bin" pull "$destination" --destination "$pull_dir" ${chart_flags[@]+"${chart_flags[@]}"} >/dev/null; then
    rm -rf "$pull_dir"
    PULLED_DIR=
    return 2
  fi
  local -a pulled=()
  local f=
  for f in "$pull_dir"/*.tgz "$pull_dir"/*.tar.gz; do
    [[ -e $f ]] && pulled+=("$f")
  done
  if [[ ${#pulled[@]} -ne 1 ]]; then
    rm -rf "$pull_dir"
    PULLED_DIR=
    return 2
  fi
  rc=0
  inspect_local_chart "${pulled[0]}" || rc=$?
  if [[ $rc != 0 ]]; then
    if [[ $rc == 1 ]]; then
      install_destination=${pulled[0]}
    else
      rm -rf "$pull_dir"
      PULLED_DIR=
    fi
    return "$rc"
  fi
  install_destination=${pulled[0]}
  return 0
}

if [[ $operation == upgrade ]]; then
  if chart_supports_handoff_holder "$@"; then
    # Helm merges literal values after the other --set variants. Insert them
    # before any `--` option terminator so Helm parses them as flags.
    holder_args=()
    for prefix in "${handoff_holder_prefixes[@]}"; do
      holder_key="${prefix}governance.handoffHolder"
      holder_args+=(--set-literal "$holder_key=$holder_id" --set-string "$holder_key=$holder_id")
    done
    injected=()
    inserted=0
    for arg in "$@"; do
      if [[ $inserted == 0 && $arg == -- ]]; then
        injected+=("${holder_args[@]}")
        inserted=1
      fi
      injected+=("$arg")
    done
    if [[ $inserted == 0 ]]; then
      injected+=("${holder_args[@]}")
    fi
    set -- "${injected[@]}"
  elif [[ $? != 1 ]]; then
    echo "handoff upgrade: could not inspect governance.handoffHolder support in chart '$destination'" >&2
    exit 1
  fi
fi

get_lease() {
  "$kubectl_bin" "${kube_args[@]}" get leases.coordination.k8s.io "$lease" -o json
}

lease_delete_options() {
  jq -ce --arg holder "$holder_id" '
    select(.spec.holderIdentity == $holder)
    | .metadata
    | select((.uid // "") != "" and (.resourceVersion // "") != "")
    | {apiVersion: "v1", kind: "DeleteOptions", preconditions: {uid, resourceVersion}}
  '
}

release_lease() {
  local status=$? delete_options cleanup_error=
  trap '' HUP INT TERM
  if [[ $acquired == 1 ]]; then
    # Bind the delete to the exact Lease revision whose holder we checked.
    delete_options=$reconciled_delete_options
    if [[ -z $delete_options ]] && ! delete_options=$(get_lease | lease_delete_options); then
      cleanup_error="could not confirm ownership of"
    elif ! "$kubectl_bin" "${kube_args[@]}" delete --raw \
      "/apis/coordination.k8s.io/v1/namespaces/$namespace/leases/$lease" -f - >/dev/null <<< "$delete_options"; then
      cleanup_error="could not delete"
    fi
    if [[ -n $cleanup_error ]]; then
      echo "handoff $operation: $cleanup_error Lease '$lease' in namespace '$namespace' (context '${target[1]}', holder '$holder_id'). Check the Lease manually and delete it only after confirming its recorded holder has stopped." >&2
      [[ $status != 0 ]] || status=1
    fi
  fi
  if [[ -n ${PULLED_DIR:-} ]]; then
    rm -rf "$PULLED_DIR"
  fi
  exit "$status"
}
trap release_lease EXIT

for verb in create get delete; do
  if ! allowed=$("$kubectl_bin" "${kube_args[@]}" auth can-i "$verb" leases.coordination.k8s.io) || [[ $allowed != yes ]]; then
    echo "handoff $operation: grant '$verb' on leases.coordination.k8s.io in namespace '$namespace' (context '${target[1]}') before retrying" >&2
    exit 1
  fi
done

# Record signals during acquisition so a successful create can still be cleaned up.
trap 'interrupted=129' HUP
trap 'interrupted=130' INT
trap 'interrupted=143' TERM
if "$kubectl_bin" "${kube_args[@]}" create -f - >/dev/null <<LEASE
apiVersion: coordination.k8s.io/v1
kind: Lease
metadata:
  name: "$lease"
  namespace: "$namespace"
  annotations:
    busbar.dev/handoff-operation: "$operation"
spec:
  holderIdentity: "$holder_id"
LEASE
then
  acquired=1
else
  # The server may have created the Lease before the client lost the response.
  # Always run at least one get_lease ownership check even if a signal arrived during create,
  # so a persisted Lease belonging to this holder is never orphaned.
  attempts_made=0
  for (( attempt=1; attempt<=reconcile_attempts; attempt++ )); do
    attempts_made=$attempt
    if observed_lease=$(get_lease); then
      if reconciled_delete_options=$(lease_delete_options <<< "$observed_lease"); then
        acquired=1
        echo "handoff $operation: Lease create failed for '$namespace/$lease' (holder '$holder_id'); releasing the confirmed Lease before retry" >&2
        if [[ $interrupted != 0 ]]; then
          exit "$interrupted"
        fi
        exit 1
      fi
      if jq -e --arg holder "$holder_id" '
        .spec.holderIdentity | strings | select(length > 0 and . != $holder)
      ' >/dev/null <<< "$observed_lease"; then
        echo "handoff $operation: could not acquire Lease '$lease' in namespace '$namespace' (context '${target[1]}', holder '$holder_id'); another holder owns it" >&2
        exit 1
      fi
    fi
    if (( attempt < reconcile_attempts )) && [[ $interrupted == 0 ]]; then
      sleep "$reconcile_interval" &
      sleep_pid=$!
      wait "$sleep_pid" || true
      kill "$sleep_pid" 2>/dev/null || true
    fi
    if [[ $interrupted != 0 ]]; then
      break
    fi
  done
  echo "handoff $operation: could not confirm ownership of Lease '$namespace/$lease' after $attempts_made attempts (context '${target[1]}', holder '$holder_id'). Inspect the Lease and remove it only after confirming its recorded holder has stopped." >&2
  if [[ $interrupted != 0 ]]; then
    exit "$interrupted"
  fi
  exit 1
fi
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ $interrupted != 0 ]]; then
  exit "$interrupted"
fi

preflight_args=("${target[@]}")
if [[ -n $app_name ]]; then
  preflight_args+=(--name "$app_name")
fi
if [[ -n $chart_name ]]; then
  preflight_args+=(--chart-name "$chart_name")
fi
"$script_dir/handoff-preflight.sh" "${preflight_args[@]}" "$namespace" "$release"
"$helm_bin" "$operation" "$release" "$install_destination" --namespace "$namespace" "${target[@]}" "$@"
