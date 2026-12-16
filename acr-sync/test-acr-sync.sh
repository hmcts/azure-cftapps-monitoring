#!/usr/bin/env sh
# Run inside the monitor image with --network none. Use its real shell, jp and date.
set -e

digest="sha256:$(printf '%064d' 1)"
other="sha256:$(printf '%064d' 2)"
latest=prod-abc1234-20261204135736
published=2020-01-01T00:00:00Z

# Stub only the service account and HTTP boundaries.
cat() {
  if [ "$1" = /run/secrets/kubernetes.io/serviceaccount/token ]; then
    echo test-token
  else
    command cat "$@"
  fi
}

curl() {
  case "$*" in
    */namespaces/) echo '{"items":[{"metadata":{"name":"example"}}]}' ;;
    */namespaces/example/pods/*)
      command cat <<EOF
{"items":[{"status":{"phase":"Running"},"spec":{"containers":[
  {"image":"registry.example/team/app:$deployed"},
  {"image":"registry.example/team/other:$latest"},
  {"image":"registry.example/team/prod-worker@$digest"}
]}}]}
EOF
      ;;
    */oauth2/token*) echo '{"access_token":"fake"}' ;;
    */acr/v1/team/app/_tags*|*/acr/v1/team/other/_tags*)
      command cat <<EOF
{"tags":[
  {"name":"prod-old","digest":"$other","lastUpdateTime":"2019-01-01T00:00:00Z"},
  {"name":"$latest","lastUpdateTime":"$published"$digest_field},
  {"name":"dev-new","digest":"$other","lastUpdateTime":"2099-01-01T00:00:00Z"}
]}
EOF
      ;;
    */namespaces/example) echo '{"metadata":{"labels":{"slackChannel":"example"}}}' ;;
    *https://slack.invalid) echo "POST $*" ;;
    *) echo "Unexpected request: $*" >&2; exit 1 ;;
  esac
}

check() {
  deployed=$1
  expected=$2
  registry_digest=${3-$digest}
  digest_field=${registry_digest:+,\"digest\":\"$registry_digest\"}
  result=$(
    set -- test-cluster https://slack.invalid default warning 100
    # shellcheck disable=SC1091
    . /check-acr-aks-sync-rest.sh
  )
  # The unpinned image must always match. A digest-only reference has no prod tag to check.
  echo "$result" | grep -Fq "synced on tag team/other:$latest"
  if echo "$result" | grep -q 'prod-worker'; then exit 1; fi
  echo "$result" | grep -Fq "$expected" || { echo "$result" >&2; exit 1; }
  posts=$(echo "$result" | grep -c '^POST ' || true)
  case "$expected" in
    Warning*)
      [ "$posts" -eq 1 ]
      echo "$result" | grep '^POST ' | grep -Fq "$expected"
      ;;
    *) [ "$posts" -eq 0 ] ;;
  esac
}

check "$latest@$digest" "synced on tag team/app:$latest@$digest"
check "$latest" "synced on tag team/app:$latest"
check "prod-old" "Warning: AKS cluster test-cluster is running team/app:prod-old instead of team/app:$latest"
check "prod-old@$digest" "Warning: AKS cluster test-cluster is running team/app:prod-old@$digest instead of team/app:$latest"
check "$latest@$other" "Warning: AKS cluster test-cluster is running team/app:$latest@$other instead of team/app:$latest@$digest"
check "$latest@$digest" "Error: missing ACR digest for team/app:$latest" ""
# A digest mismatch during rollout should not post an alert.
published=$(date -u +%Y-%m-%dT%H:%M:%SZ)
check "$latest@$other" "Namespace example"
echo 'ACR sync tests passed'
