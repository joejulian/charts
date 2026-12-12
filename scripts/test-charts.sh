#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"${REPO_ROOT}/scripts/check-image-repositories.sh"
"${REPO_ROOT}/scripts/setup-helm-repos.sh"

build_dependencies() {
  local chart_dir="$1"
  if grep -q '^dependencies:' "${chart_dir}/Chart.yaml" 2>/dev/null; then
    helm dependency build "${chart_dir}"
  fi
}

wait_for_workloads() {
  local namespace="$1"
  local resource

  while read -r resource; do
    [[ -z "${resource}" ]] || kubectl -n "${namespace}" rollout status "${resource}" --timeout=5m
  done < <(kubectl -n "${namespace}" get deployment,statefulset,daemonset -o name 2>/dev/null || true)
}

assert_cyrus_imap_ready() {
  local namespace="$1"
  local endpoint_ip=""

  for _ in {1..30}; do
    endpoint_ip="$(kubectl -n "${namespace}" get endpoints cyrus-imap -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null || true)"
    if [[ -n "${endpoint_ip}" ]]; then
      return 0
    fi
    sleep 2
  done

  echo "cyrus-imap service has no ready endpoints in namespace ${namespace}" >&2
  return 1
}

assert_cyrus_imap_mount_guard() {
  local namespace="$1"
  local pod

  pod="$(kubectl -n "${namespace}" get pods \
    -l app.kubernetes.io/name=cyrus-imap \
    --field-selector=status.phase=Running \
    --sort-by=.metadata.creationTimestamp \
    -o name | tail -n 1)"
  if [[ -z "${pod}" ]]; then
    echo "cyrus-imap has no running pod in namespace ${namespace}" >&2
    return 1
  fi

  kubectl -n "${namespace}" exec "${pod}" -c cyrus-imap -- \
    /bin/sh -ec '/usr/sbin/mountpoint -q /data/imap_db/socket
/usr/sbin/ss -H -lnt "sport = :143" | /usr/bin/grep -q .'
}

assert_cyrus_imap_probe_recovery() {
  local namespace="$1"
  local pod restarts ready current recovered=false removed=false
  pod="$(kubectl -n "${namespace}" get pods -l app.kubernetes.io/name=cyrus-imap \
    -o json | jq -er '[.items[] | select(.metadata.deletionTimestamp == null) |
      select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))] |
      if length == 1 then .[0].metadata.name else error("expected one ready Cyrus pod") end')"
  restarts="$(kubectl -n "${namespace}" get pod "${pod}" -o json | \
    jq '.status.containerStatuses[] | select(.name == "cyrus-imap") | .restartCount')"

  # Keep TCP listeners open while preventing IMAP protocol responses.
  kubectl -n "${namespace}" exec "${pod}" -c cyrus-imap -- \
    /bin/bash -ec 'pkill -STOP -x master; pkill -STOP -x imapd'
  kubectl -n "${namespace}" wait --for=condition=Ready=false "pod/${pod}" --timeout=60s
  for _ in {1..10}; do
    if kubectl -n "${namespace}" get endpointslices \
      -l kubernetes.io/service-name=cyrus-imap -o json | \
      jq -e '[.items[].endpoints[]? | select(.conditions.ready == true)] | length == 0' >/dev/null; then
      removed=true
      break
    fi
    sleep 1
  done
  if [[ "${removed}" != true ]]; then
    echo "Cyrus remained a ready service endpoint after IMAP stopped responding" >&2
    return 1
  fi

  for _ in {1..90}; do
    read -r current ready < <(kubectl -n "${namespace}" get pod "${pod}" -o json | \
      jq -r '.status.containerStatuses[] | select(.name == "cyrus-imap") | "\(.restartCount) \(.ready)"')
    if (( current > restarts )) && [[ "${ready}" == true ]]; then
      recovered=true
      break
    fi
    sleep 2
  done
  if [[ "${recovered}" != true ]]; then
    echo "Cyrus failed to restart and recover after IMAP stopped responding" >&2
    return 1
  fi
  kubectl -n "${namespace}" exec "${pod}" -c cyrus-imap -- \
    /usr/bin/timeout 8s /bin/bash /config/healthcheck.sh true true
  assert_cyrus_imap_ready "${namespace}"
}

hostpath_pv_remediator_job_manifest() {
  local namespace="$1"
  local node="$2"
  local repair_service_account="$3"
  local incident_id="$4"

  cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: hostpath-pv-remediator-${incident_id}
  namespace: ${namespace}
  labels:
    app.kubernetes.io/managed-by: hostpath-pv-remediator
    hostpath-pv-remediator/incident-id: ${incident_id}
  annotations:
    hostpath-pv-remediator/node-name: ${node}
spec:
  backoffLimit: 0
  completions: 1
  parallelism: 1
  activeDeadlineSeconds: 600
  ttlSecondsAfterFinished: 86400
  podReplacementPolicy: Failed
  template:
    metadata:
      labels:
        app.kubernetes.io/managed-by: hostpath-pv-remediator
        hostpath-pv-remediator/incident-id: ${incident_id}
      annotations:
        hostpath-pv-remediator/node-name: ${node}
    spec:
      nodeName: ${node}
      hostPID: true
      restartPolicy: Never
      serviceAccountName: ${repair_service_account}
      automountServiceAccountToken: false
      enableServiceLinks: false
      terminationGracePeriodSeconds: 5
      tolerations:
        - operator: Exists
      containers:
        - name: repair
          image: registry.k8s.io/e2e-test-images/agnhost@sha256:1c5d47ecd9c4fca235ec0eeb9af0c39d8dd981ae703805a1f23676a9bf47c3bb
          imagePullPolicy: IfNotPresent
          args:
            - repair
            - --incident-id=${incident_id}
            - --mount-target=/tmp/hostpath_pv
            - --expected-fstype=fuse.example
            - --expected-source=example.invalid:/volume
            - --systemd-unit=tmp-hostpath_pv.mount
            - --waiting-threshold=8
            - --verify-timeout=5m0s
            - --poll-interval=5s
            - --nsenter-path=/usr/bin/nsenter
            - --fuse-root=/host-sys/fs/fuse/connections
            - --state-dir=/host-state
          securityContext:
            privileged: true
            allowPrivilegeEscalation: true
            readOnlyRootFilesystem: true
            runAsUser: 0
            seccompProfile:
              type: Unconfined
          volumeMounts:
            - name: fuse-connections
              mountPath: /host-sys/fs/fuse/connections
            - name: host-state
              mountPath: /host-state
      volumes:
        - name: fuse-connections
          hostPath:
            path: /sys/fs/fuse/connections
            type: Directory
        - name: host-state
          hostPath:
            path: /var/lib/hostpath-pv-remediator
            type: DirectoryOrCreate
EOF
}

assert_hostpath_pv_remediator_job_lifecycle() (
  local namespace="$1"
  local controller_user="$2"
  local node="$3"
  local repair_service_account="$4"
  local incident_id="$5"
  local job_name="hostpath-pv-remediator-${incident_id}"
  local pod_name=""

  trap 'kubectl -n "${namespace}" delete job "${job_name}" --ignore-not-found=true --wait=true >/dev/null 2>&1 || true' EXIT

  hostpath_pv_remediator_job_manifest \
    "${namespace}" "${node}" "${repair_service_account}" "${incident_id}" |
    kubectl --as="${controller_user}" create -f -

  for _ in {1..60}; do
    pod_name="$(kubectl -n "${namespace}" get pods \
      -l "hostpath-pv-remediator/incident-id=${incident_id}" \
      -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    [[ -z "${pod_name}" ]] || break
    sleep 1
  done
  if [[ -z "${pod_name}" ]]; then
    echo "hostpath-pv-remediator exact Job did not produce a child Pod" >&2
    kubectl -n "${namespace}" describe job "${job_name}" >&2 || true
    return 1
  fi

  kubectl -n "${namespace}" wait --for=condition=Failed "job/${job_name}" --timeout=2m
  if [[ "$(kubectl -n "${namespace}" get pod "${pod_name}" -o json | jq '(.metadata.finalizers // []) | length')" -ne 0 ]]; then
    echo "hostpath-pv-remediator Job controller could not remove the child Pod tracking finalizer" >&2
    return 1
  fi
)

assert_hostpath_pv_remediator_admission() {
  local namespace="$1"
  local release_name="$2"
  local controller_service_account
  local controller_user
  local controller_pod
  local denied_output
  local binding_count
  local incident_id="deadbeef01234567"
  local node
  local policy_count
  local repair_service_account

  controller_service_account="$(kubectl -n "${namespace}" get deployment "${release_name}" \
    -o jsonpath='{.spec.template.spec.serviceAccountName}')"
  controller_user="system:serviceaccount:${namespace}:${controller_service_account}"
  repair_service_account="$(kubectl -n "${namespace}" get serviceaccounts \
    -l app.kubernetes.io/component=repair \
    -o jsonpath='{.items[0].metadata.name}')"
  node="$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')"

  kubectl --as="${controller_user}" annotate node "${node}" \
    hostpath-pv-remediator/phase=Observed \
    --overwrite --dry-run=server >/dev/null

  if kubectl --as="${controller_user}" annotate node "${node}" \
    hostpath-pv-remediator/approved-incident=abcdef0123456789 \
    --overwrite --dry-run=server >/dev/null 2>&1; then
    echo "hostpath-pv-remediator controller could self-approve an incident" >&2
    return 1
  fi

  policy_count="$(kubectl get validatingadmissionpolicies \
    -l "app.kubernetes.io/instance=${release_name}" -o name | wc -l)"
  if [[ "${policy_count}" -ne 4 ]]; then
    echo "hostpath-pv-remediator expected four admission policies, found ${policy_count}" >&2
    return 1
  fi
  binding_count="$(kubectl get validatingadmissionpolicybindings \
    -l "app.kubernetes.io/instance=${release_name}" -o name | wc -l)"
  if [[ "${binding_count}" -ne 4 ]]; then
    echo "hostpath-pv-remediator expected four admission policy bindings, found ${binding_count}" >&2
    return 1
  fi

  if denied_output="$(kubectl -n "${namespace}" run heist-privileged-init \
    --image=registry.k8s.io/e2e-test-images/agnhost:2.53 \
    --restart=Never \
    --overrides='{"spec":{"initContainers":[{"name":"basher-tarr","image":"registry.k8s.io/e2e-test-images/agnhost:2.53","securityContext":{"privileged":true}}]}}' \
    --dry-run=server 2>&1)"; then
    echo "hostpath-pv-remediator accepted a directly created privileged init Pod" >&2
    return 1
  fi
  if ! grep -Fq 'Only the configured Kubernetes Job controller may create a repair Pod.' <<<"${denied_output}"; then
    echo "hostpath-pv-remediator rejected the privileged init Pod for an unexpected reason: ${denied_output}" >&2
    return 1
  fi

  controller_pod="$(kubectl -n "${namespace}" get pods \
    -l app.kubernetes.io/component=controller \
    -o jsonpath='{.items[0].metadata.name}')"
  if denied_output="$(kubectl -n "${namespace}" exec "${controller_pod}" -- /bin/true 2>&1)"; then
    echo "hostpath-pv-remediator allowed interactive Pod exec" >&2
    return 1
  fi
  if ! grep -Fq 'Interactive Pod access is forbidden in the remediation namespace.' <<<"${denied_output}"; then
    echo "hostpath-pv-remediator rejected Pod exec for an unexpected reason: ${denied_output}" >&2
    return 1
  fi

  assert_hostpath_pv_remediator_job_lifecycle \
    "${namespace}" "${controller_user}" "${node}" "${repair_service_account}" "${incident_id}"

  if denied_output="$(hostpath_pv_remediator_job_manifest \
    "${namespace}" "${node}" "${repair_service_account}" "ba5eba1101234567" |
    kubectl create --dry-run=client -o json -f - |
    jq '.spec.backoffLimit = 1' |
    kubectl --as="${controller_user}" create --dry-run=server -f - 2>&1)"; then
    echo "hostpath-pv-remediator accepted a retry-enabled repair Job" >&2
    return 1
  fi
  if ! grep -Fq 'retry, replacement, completion, concurrency, deadline, and TTL contract is immutable' <<<"${denied_output}"; then
    echo "hostpath-pv-remediator rejected the retry mutation for an unexpected reason: ${denied_output}" >&2
    return 1
  fi
}

assert_hostpath_pv_remediator_render_guards() {
  local chart_dir="$1"
  local values_file="$2"
  local digest="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  local -a values_args=()

  if [[ -f "${values_file}" ]]; then
    values_args=(-f "${values_file}")
  fi

  if helm template heist-initial "${chart_dir}" "${values_args[@]}" \
    --set remediation.enabled=true \
    --set "image.digest=${digest}" >/dev/null 2>&1; then
    echo "hostpath-pv-remediator allowed remediation during its initial install" >&2
    return 1
  fi

  if helm template --is-upgrade heist-upgrade "${chart_dir}" "${values_args[@]}" \
    --set remediation.enabled=true \
    --set admissionPolicy.enabled=false \
    --set "image.digest=${digest}" >/dev/null 2>&1; then
    echo "hostpath-pv-remediator allowed active remediation without admission policies" >&2
    return 1
  fi

  helm template --is-upgrade heist-upgrade "${chart_dir}" "${values_args[@]}" \
    --set remediation.enabled=true \
    --set "image.digest=${digest}" >/dev/null
}

assert_home_assistant_image_prepull_render() {
  local chart_dir="$1"
  local chart_app_version
  local fixture="${REPO_ROOT}/ci/fixtures/home-assistant/prepull-values.yaml"
  local default_image_render
  local install_render
  local upgrade_render

  install_render="$(helm template heist-initial "${chart_dir}" --values "${fixture}")"
  if grep -Fq '"helm.sh/hook": pre-upgrade' <<<"${install_render}"; then
    echo "home-assistant rendered its image pre-pull hook during initial install" >&2
    return 1
  fi

  upgrade_render="$(helm template --is-upgrade heist-upgrade "${chart_dir}" --values "${fixture}")"
  for expected in \
    'kind: Job' \
    'name: heist-upgrade-image-prepull' \
    '"helm.sh/hook": pre-upgrade' \
    '"helm.sh/hook-delete-policy": before-hook-creation,hook-succeeded' \
    'activeDeadlineSeconds: 4500' \
    'example.invalid/usb-node: "true"' \
    'ghcr.io/joejulian/container-images/home-assistant:heist-movie@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'; do
    if ! grep -Fq "${expected}" <<<"${upgrade_render}"; then
      echo "home-assistant image pre-pull render is missing: ${expected}" >&2
      return 1
    fi
  done

  chart_app_version="$(python3 "${REPO_ROOT}/scripts/chart_yaml.py" json --file "${chart_dir}/Chart.yaml" | jq -r .appVersion)"
  default_image_render="$(helm template --is-upgrade heist-default "${chart_dir}" --set imagePrePull.enabled=true)"
  if ! grep -Fq "ghcr.io/joejulian/container-images/home-assistant:${chart_app_version}" \
    <<<"${default_image_render}"; then
    echo "home-assistant image pre-pull did not default to chart.appVersion" >&2
    return 1
  fi
}

assert_kadalu_component_boundaries() {
  local immutable_operator_render
  local operator_render
  local migration_render
  local csi_render
  local csi_handoff_render
  local storage_render
  local storage_handoff_render

  operator_render="$(helm template operator "${REPO_ROOT}/charts/kadalu-operator" \
    --namespace kadalu)"
  immutable_operator_render="$(helm template operator "${REPO_ROOT}/charts/kadalu-operator" \
    --namespace kadalu \
    --set-string 'operator.image.fullOverride=registry.example.invalid/kadalu-operator:test@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa')"
  migration_render="$(helm template operator "${REPO_ROOT}/charts/kadalu-operator" \
    --namespace kadalu --set migration.retainComponentRBAC=true)"
  csi_render="$(helm template csi "${REPO_ROOT}/charts/kadalu-csi" \
    --namespace kadalu)"
  csi_handoff_render="$(helm template csi "${REPO_ROOT}/charts/kadalu-csi" \
    --namespace kadalu --set migration.retainDuringOperatorHandoff=true)"
  storage_render="$(helm template storage "${REPO_ROOT}/charts/kadalu-storage" \
    --namespace kadalu)"
  storage_handoff_render="$(helm template storage "${REPO_ROOT}/charts/kadalu-storage" \
    --namespace kadalu --set migration.retainDuringOperatorHandoff=true)"

  if grep -Eq '^kind: (DaemonSet|StatefulSet|CSIDriver)$' \
    <<<"${csi_render}${storage_render}"; then
    echo "Kadalu component charts must not take generated workload ownership" >&2
    return 1
  fi
  if grep -Fq 'helm.sh/resource-policy: keep' <<<"${operator_render}"; then
    echo "Kadalu operator keep policy escaped the explicit migration gate" >&2
    return 1
  fi
  if grep -Fq 'helm.sh/resource-policy: keep' <<<"${csi_render}${storage_render}"; then
    echo "Kadalu component keep policy escaped the explicit migration gate" >&2
    return 1
  fi
  if [[ "$(grep -Fc 'helm.sh/resource-policy: keep' <<<"${csi_handoff_render}")" -ne 12 ]]; then
    echo "Kadalu CSI handoff must retain all 12 adopted resources" >&2
    return 1
  fi
  if [[ "$(grep -Fc 'helm.sh/resource-policy: keep' <<<"${storage_handoff_render}")" -ne 1 ]]; then
    echo "Kadalu storage handoff must retain its adopted service account" >&2
    return 1
  fi
  if ! grep -Fq 'image: registry.example.invalid/kadalu-operator:test@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' \
    <<<"${immutable_operator_render}"; then
    echo "Kadalu operator immutable full image override was not preserved exactly" >&2
    return 1
  fi
  for expected in \
    'helm.sh/resource-policy: keep' \
    'name: kadalu-csi-nodeplugin' \
    'name: kadalu-csi-provisioner' \
    'name: kadalu-server-sa'; do
    if ! grep -Fq "${expected}" <<<"${migration_render}"; then
      echo "Kadalu migration render is missing: ${expected}" >&2
      return 1
    fi
  done
  for expected in \
    'name: kadalu-csi-config' \
    'driverImage:' \
    'nodeDriverRegistrarImage:' \
    'loggingImage:'; do
    if ! grep -Fq "${expected}" <<<"${csi_render}"; then
      echo "Kadalu CSI contract is missing: ${expected}" >&2
      return 1
    fi
  done
  for expected in 'name: kadalu-server-config' 'image:'; do
    if ! grep -Fq "${expected}" <<<"${storage_render}"; then
      echo "Kadalu storage contract is missing: ${expected}" >&2
      return 1
    fi
  done
}

run_chart_tests() {
  local chart_name="$1"
  local release_name="$2"
  local namespace="$3"

  case "${chart_name}" in
    zigbee-bridge)
      kubectl -n "${namespace}" exec "statefulset/zigbee-bridge" -- bash -ec '
test "$(id -u)" = 10001
test -s /var/lib/zigbee-bridge/data/registry.sqlite3
mode=$(stat -c %a /var/lib/zigbee-bridge/data)
test "$((8#$mode & 077))" = 0
printf fixture-persistence > /var/lib/zigbee-bridge/data/fixture-marker
exec 3<>/dev/tcp/127.0.0.1/8080
printf "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" >&3
IFS= read -r response <&3
[[ "$response" == "HTTP/1.1 200"* ]]
'
      kubectl -n "${namespace}" rollout restart statefulset/zigbee-bridge
      kubectl -n "${namespace}" rollout status statefulset/zigbee-bridge --timeout=5m
      kubectl -n "${namespace}" exec statefulset/zigbee-bridge -- bash -ec '
test "$(cat /var/lib/zigbee-bridge/data/fixture-marker)" = fixture-persistence
test -s /var/lib/zigbee-bridge/data/registry.sqlite3
mode=$(stat -c %a /var/lib/zigbee-bridge/data)
test "$((8#$mode & 077))" = 0
'
      ;;
    unifi-network)
      kubectl -n "${namespace}" exec "deployment/${release_name}" -c mongodb -- \
        sh -ec 'uname -r; ulimit -Sn; ulimit -Hn'
      kubectl -n "${namespace}" exec "deployment/${release_name}" -c mongodb -- \
        mongosh --quiet --port 27117 --eval \
        'db.getSiblingDB("chart_fixture").marker.updateOne({_id:"persistent"},{$set:{value:"survives-recreation"}},{upsert:true})'
      kubectl -n "${namespace}" rollout restart "deployment/${release_name}"
      kubectl -n "${namespace}" rollout status "deployment/${release_name}" --timeout=5m
      kubectl -n "${namespace}" exec "deployment/${release_name}" -c mongodb -- \
        mongosh --quiet --port 27117 --eval \
        'quit(db.getSiblingDB("chart_fixture").marker.countDocuments({_id:"persistent",value:"survives-recreation"}) === 1 ? 0 : 1)'
      if ! helm test "${release_name}" -n "${namespace}" --timeout 5m --logs; then
        kubectl -n "${namespace}" get service,endpointslice -o yaml
        kubectl -n "${namespace}" logs "deployment/${release_name}" -c main --tail=40 || true
        return 1
      fi
      ;;
    stable-diffusion)
      if helm template invalid "${REPO_ROOT}/charts/stable-diffusion" --set-json 'resources.limits=null' >/dev/null 2>&1; then
        echo "stable-diffusion must reject missing memory/CPU limits" >&2
        return 1
      fi
      kubectl -n "${namespace}" exec "deployment/${release_name}" -- python3 -c '
from pathlib import Path
assert Path("/sys/fs/cgroup/memory.max").read_text().strip() == "134217728"
quota, period = map(int, Path("/sys/fs/cgroup/cpu.max").read_text().split())
assert quota / period == 0.1
try:
    Path("/models/write-must-fail").write_text("bad")
except OSError:
    pass
else:
    raise AssertionError("model volume must be read-only")
'
      helm test "${release_name}" -n "${namespace}" --timeout 5m
      ;;
    ha-todo-mcp)
      helm test "${release_name}" -n "${namespace}" --timeout 5m --logs
      ;;
    mosquitto)
      kubectl -n "${namespace}" exec "deployment/${release_name}" -- \
        mosquitto_pub -h 127.0.0.1 -t ci/retention -m retained-fixture -q 1 -r
      kubectl -n "${namespace}" rollout restart "deployment/${release_name}"
      kubectl -n "${namespace}" rollout status "deployment/${release_name}" --timeout=5m
      local retained
      retained="$(kubectl -n "${namespace}" exec "deployment/${release_name}" -- \
        mosquitto_sub -h 127.0.0.1 -t ci/retention -C 1 -W 10)"
      [[ "${retained}" == "retained-fixture" ]] || return 1
      ;;
    cyrus-imap)
      assert_cyrus_imap_ready "${namespace}"
      assert_cyrus_imap_mount_guard "${namespace}"
      kubectl -n "${namespace}" get deployment "${release_name}" -o json | \
        jq -e '.spec.template.spec.containers[] | select(.name == "cyrus-imap") |
          [.startupProbe, .readinessProbe, .livenessProbe] |
          all(.exec.command[3] == "/config/healthcheck.sh" and
              .tcpSocket == null and (.initialDelaySeconds // 0) == 0)' >/dev/null
      ;;
    hostpath-pv-remediator)
      helm test "${release_name}" -n "${namespace}" --timeout 5m
      assert_hostpath_pv_remediator_admission "${namespace}" "${release_name}"
      ;;
    *)
      helm test "${release_name}" -n "${namespace}" --timeout 5m
      ;;
  esac
}

setup_chart_fixtures() {
  local chart_name="$1"
  local namespace="$2"

  case "${chart_name}" in
    cyrus-imap)
      python3 "${REPO_ROOT}/ci/fixtures/cyrus-imap/setup-tls.py" "${namespace}"
      ;;
    zigbee-bridge)
      kubectl -n "${namespace}" create configmap zigbee-bridge-config \
        --from-file=config.toml="${REPO_ROOT}/ci/fixtures/zigbee-bridge/config.toml" \
        --dry-run=client -o yaml | kubectl apply -f -
      kubectl -n "${namespace}" create secret generic zigbee-bridge-credentials \
        --from-literal=ZIGBEE_FRONTEND_TOKEN=fixture-token-not-a-real-credential \
        --dry-run=client -o yaml | kubectl apply -f -
      if [[ -n "${ZIGBEE_BRIDGE_PULL_CONFIG_JSON:-}" ]]; then
        printf '%s' "${ZIGBEE_BRIDGE_PULL_CONFIG_JSON}" | \
          kubectl -n "${namespace}" create secret generic zigbee-bridge-registry \
          --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson=/dev/stdin \
          --dry-run=client -o yaml | kubectl apply -f -
      fi
      ;;
    postfix)
      kubectl -n "${namespace}" create configmap postfix \
        --from-file=main.cf="${REPO_ROOT}/ci/fixtures/postfix/main.cf" \
        --from-file=master.cf="${REPO_ROOT}/ci/fixtures/postfix/master.cf" \
        --dry-run=client -o yaml | kubectl apply -f -
      ;;
    unifi-cam-proxy)
      kubectl -n "${namespace}" create secret generic unifi-cam-proxy-env \
        --from-literal=PROTECT_NVR_HOST=protect.example.invalid \
        --from-literal=PROTECT_NVR_USERNAME=test-user \
        --from-literal=PROTECT_NVR_PASSWORD=test-password \
        --from-literal=PROTECT_TOKEN=test-token \
        --from-literal=CAMERA_DISPLAY_IP=192.0.2.10 \
        --from-literal=CAMERA_NAME=front-door \
        --from-literal=CAMERA_MODEL=UVC_G4_Dome \
        --from-literal=CAMERA_MAC=AA:BB:CC:DD:EE:FF \
        --dry-run=client -o yaml | kubectl apply -f -
      kubectl -n "${namespace}" create secret generic unifi-cam-proxy-identity \
        --from-file=client.pem="${REPO_ROOT}/ci/fixtures/unifi-cam-proxy/client.pem" \
        --dry-run=client -o yaml | kubectl apply -f -
      ;;
    onstar2mqtt)
      if [[ -n "${ONSTAR2MQTT_TEST_SECRET:-}" ]]; then
        printf '%s\n' "${ONSTAR2MQTT_TEST_SECRET}" | kubectl -n "${namespace}" apply -f -
      fi
      ;;
  esac
}

setup_image_pull_secret() {
  local namespace="$1"

  if [[ -z "${GHCR_PULL_USERNAME:-}" || -z "${GHCR_PULL_PASSWORD:-}" ]]; then
    return
  fi

  kubectl -n "${namespace}" create secret docker-registry ghcr-auth \
    --docker-server=ghcr.io \
    --docker-username="${GHCR_PULL_USERNAME}" \
    --docker-password="${GHCR_PULL_PASSWORD}" \
    --dry-run=client -o yaml | kubectl apply -f -
}

install_chart_with_diagnostics() {
  local chart_name="$1" namespace="$2" release_name="$3"
  shift 3
  if [[ "${chart_name}" != "unifi-network" ]]; then
    helm "$@"
    return
  fi

  # A fresh database must not crash during installation. Report its first
  # failure rather than hiding it behind Helm's deployment-ready timeout.
  helm "$@" &
  local helm_pid=$!
  while kill -0 "${helm_pid}" 2>/dev/null; do
    if kubectl -n "${namespace}" get pods -o json 2>/dev/null | jq -e '
      any(.items[]?.status.containerStatuses[]?;
        .name == "mongodb" and (.lastState.terminated.exitCode // 0) != 0)
    ' >/dev/null; then
      kubectl -n "${namespace}" get pods -o json | jq '
        .items[] | {name:.metadata.name, containers:.status.containerStatuses}'
      kubectl -n "${namespace}" logs "deployment/${release_name}" -c mongodb --previous --tail=80 || true
      kubectl -n "${namespace}" logs "deployment/${release_name}" -c mongodb --tail=80 || true
      kill "${helm_pid}" 2>/dev/null || true
      wait "${helm_pid}" || true
      return 1
    fi
    sleep 2
  done
  wait "${helm_pid}"
}

test_chart() {
  local chart_dir="$1"
  local chart_name
  local namespace
  local release_name
  local values_file
  local -a helm_args
  local -a previous_helm_args

  chart_name="$(basename "${chart_dir}")"
  namespace="ci-${chart_name}"
  release_name="${chart_name}"
  values_file="${REPO_ROOT}/ci/values/${chart_name}.yaml"
  helm_args=(upgrade --install "${chart_name}" "${chart_dir}" -n "${namespace}" --create-namespace --wait --timeout 10m)

  if [[ "${chart_name}" == "onstar2mqtt" && -z "${ONSTAR2MQTT_TEST_SECRET:-}" ]]; then
    echo "Skipping ${chart_name}; set ONSTAR2MQTT_TEST_SECRET to enable credentialed e2e coverage."
    return
  fi

  if [[ "${chart_name}" == "zigbee-bridge" ]]; then
    python3 "${REPO_ROOT}/scripts/test-zigbee-bridge.py"
    if [[ -z "${ZIGBEE_BRIDGE_TEST_IMAGE:-}" ]]; then
      echo "Skipping zigbee-bridge install; set ZIGBEE_BRIDGE_TEST_IMAGE to a published image. Render checks passed."
      return
    fi
    if [[ "${ZIGBEE_BRIDGE_TEST_IMAGE}" == *@sha256:* ]]; then
      helm_args+=(--set-string "image.repository=${ZIGBEE_BRIDGE_TEST_IMAGE%@*}" \
        --set-string "image.digest=${ZIGBEE_BRIDGE_TEST_IMAGE#*@}")
    elif [[ "${ZIGBEE_BRIDGE_TEST_IMAGE##*/}" == *:* ]]; then
      helm_args+=(--set-string "image.repository=${ZIGBEE_BRIDGE_TEST_IMAGE%:*}" \
        --set-string "image.tag=${ZIGBEE_BRIDGE_TEST_IMAGE##*:}")
    else
      echo "ZIGBEE_BRIDGE_TEST_IMAGE needs an explicit tag or sha256 digest" >&2
      return 1
    fi
    if [[ -n "${ZIGBEE_BRIDGE_PULL_CONFIG_JSON:-}" ]]; then
      helm_args+=(--set "imagePullSecrets[0].name=zigbee-bridge-registry")
    fi
  fi

  if [[ -f "${values_file}" ]]; then
    helm_args+=(-f "${values_file}")
  fi

  build_dependencies "${chart_dir}"
  if [[ "${chart_name}" == "hostpath-pv-remediator" ]]; then
    assert_hostpath_pv_remediator_render_guards "${chart_dir}" "${values_file}"
  fi
  if [[ "${chart_name}" == "home-assistant" ]]; then
    assert_home_assistant_image_prepull_render "${chart_dir}"
  fi
  if [[ "${chart_name}" == "kadalu-operator" ]]; then
    assert_kadalu_component_boundaries
  fi
  kubectl get namespace "${namespace}" >/dev/null 2>&1 || kubectl create namespace "${namespace}"
  setup_image_pull_secret "${namespace}"
  setup_chart_fixtures "${chart_name}" "${namespace}"

  if [[ "${chart_name}" == "cyrus-imap" ]]; then
    helm_args+=(--server-side=true --force-conflicts)
    previous_helm_args=(upgrade --install "${release_name}" \
      oci://ghcr.io/joejulian/charts/cyrus-imap \
      --version 0.1.4 -n "${namespace}" --server-side=false --wait --timeout 10m)
    if [[ -f "${values_file}" ]]; then
      previous_helm_args+=(-f "${values_file}")
    fi
    helm "${previous_helm_args[@]}"
    python3 "${REPO_ROOT}/ci/fixtures/cyrus-imap/legacy-probe-ownership.py" "${namespace}" seed
    helm "${previous_helm_args[@]}" --server-side=true --force-conflicts
    python3 "${REPO_ROOT}/ci/fixtures/cyrus-imap/legacy-probe-ownership.py" "${namespace}" repair
  fi

  install_chart_with_diagnostics "${chart_name}" "${namespace}" "${release_name}" "${helm_args[@]}"
  wait_for_workloads "${namespace}"

  run_chart_tests "${chart_name}" "${release_name}" "${namespace}"

  install_chart_with_diagnostics "${chart_name}" "${namespace}" "${release_name}" "${helm_args[@]}"
  wait_for_workloads "${namespace}"
  run_chart_tests "${chart_name}" "${release_name}" "${namespace}"

  if [[ "${chart_name}" == "cyrus-imap" ]]; then
    assert_cyrus_imap_probe_recovery "${namespace}"
  fi

  if [[ "${chart_name}" == "zigbee-bridge" ]]; then
    helm "${helm_args[@]}" --set maintenance=true
    wait_for_workloads "${namespace}"
    kubectl -n "${namespace}" exec statefulset/zigbee-bridge -- bash -ec '
test "$(cat /proc/1/comm)" = sleep
if (echo > /dev/tcp/127.0.0.1/8080) 2>/dev/null; then
  echo "service listener remained open in maintenance" >&2
  exit 1
fi
'
    local no_endpoints=false
    for _ in {1..10}; do
      if kubectl -n "${namespace}" get endpointslices \
        -l kubernetes.io/service-name=zigbee-bridge -o json | \
        jq -e '[.items[].endpoints[]?] | length == 0' >/dev/null; then
        no_endpoints=true
        break
      fi
      sleep 1
    done
    [[ "${no_endpoints}" == true ]] || return 1
    # A successful stopped-registry backup proves the previous service released
    # ownership. This uses synthetic data and never opens a coordinator.
    kubectl -n "${namespace}" exec statefulset/zigbee-bridge -- \
      zigbee-bridge registry-backup --config /etc/zigbee-bridge/config.toml \
      --output "/var/lib/zigbee-bridge/data/maintenance-backup-$(date +%s%N).json"
    helm "${helm_args[@]}" --set maintenance=false
    wait_for_workloads "${namespace}"
    run_chart_tests "${chart_name}" "${release_name}" "${namespace}"
  fi
}

main() {
  local chart_dir
  local -a charts

  if [[ "$#" -gt 0 ]]; then
    charts=("$@")
  else
    mapfile -t charts < <("${REPO_ROOT}/scripts/list-charts.sh")
  fi

  for chart_dir in "${charts[@]}"; do
    echo "== Testing ${chart_dir} =="
    test_chart "${chart_dir}"
  done
}

main "$@"
