#!/usr/bin/env sh
set -e

[[ "$ACR_SYNC_DEBUG" == "true" ]] && set -x

aks_cluster=${1:-$CLUSTER_NAME}
slack_webhook=${2:-$SLACK_WEBHOOK}
slack_channel=${3:-$SLACK_CHANNEL}
slack_icon=${4:-$SLACK_ICON}
acr_max_results=${5:-$ACR_MAX_RESULTS}
hmctsprivate_token_password=${6:-$HMCTSPRIVATE_TOKEN_PASSWORD}
hmctsprod_token_password=${7:-$HMCTSPROD_TOKEN_PASSWORD}
rollout_grace_seconds=${ACR_SYNC_ROLLOUT_GRACE_SECONDS:-300}

case "$rollout_grace_seconds" in
  *[!0-9]*)
    echo "Error: ACR_SYNC_ROLLOUT_GRACE_SECONDS must be a non-negative integer." >&2
    exit 1
    ;;
esac

skip_namespaces="admin default kube-node-lease kube-public kube-system neuvector"
sa_token=$(cat /run/secrets/kubernetes.io/serviceaccount/token)
[[ "$sa_token" == "" ]] && echo "Error: cannot get service account token." && exit 1
all_namespaces=$(curl -k --silent -H "Authorization: Bearer $sa_token" https://kubernetes.default.svc.cluster.local/api/v1/namespaces/ | jp -u 'join(`"\n"`, items[].metadata.name)')

for _ns in $all_namespaces
do
  for _skip_ns in $skip_namespaces; do [ "$_skip_ns" == "$_ns" ] && continue 2; done
  images=$(curl -k --silent -H "Authorization: Bearer $sa_token" https://kubernetes.default.svc.cluster.local/api/v1/namespaces/${_ns}/pods/ --insecure \
    | jp -u 'join(`"\n"`, items[?status.phase!=`"Succeeded"`].spec.containers[].image)' |grep 'prod-' |grep -v 'test:prod-' | sort |uniq)
  echo "** Namespace $_ns hosts $(echo $images |wc -w) unique images to check..."
  acr_token=""
  for _image in ${images}
  do
    # A pin adds a second colon after the tag: registry/repo:tag@sha256:hash.
    acr=${_image%%/*}
    image=${_image#*/}
    tagged_image=${image%%@*}
    case "$tagged_image" in
      *:prod-*) repo=${tagged_image%:*} ;;
      *) continue ;;
    esac

    now_ts=$(date '+%s')
    # acr access tokens are valid for 60secs
    if [[ "$acr_token" == "" ]] || [[ $(($now_ts - $acr_token_ts)) > 45 ]]
    then
      token_retries=0
      while true
      do
        [[ $token_retries -gt 2 ]] && echo "Error: cannot get acr token for repository ${repo}" && exit 1
        if  [[ ${acr} == "hmctsprivate.azurecr.io" ]] ;
        then
          set +x
          acr_credentials=$(echo -n "acrsync:$hmctsprivate_token_password" | base64 -w0)
          token_response=$(curl --silent -H "Authorization: Basic $acr_credentials" "https://${acr}/oauth2/token?scope=repository:*:metadata_read&service=${acr}")
          [[ "$ACR_SYNC_DEBUG" == "true" ]] && set -x
        elif [[ ${acr} == "hmctsprod.azurecr.io" ]] ;
        then
          set +x
          acr_credentials=$(echo -n "acr-sync:$hmctsprod_token_password" | base64 -w0)
          token_response=$(curl --silent -H "Authorization: Basic $acr_credentials" "https://${acr}/oauth2/token?scope=repository:*:metadata_read&service=${acr}")
          [[ "$ACR_SYNC_DEBUG" == "true" ]] && set -x
        else
          token_response=$(curl --silent "https://${acr}/oauth2/token?scope=repository:*:metadata_read&service=${acr}")
        fi
        [[ "$token_response" != "" ]] && break
        token_retries=$(($token_retries + 1))
      done
      acr_token=$(echo "$token_response" |jp -u 'access_token')
      acr_token_ts=$(date '+%s')
    fi

    [[ "$acr_token" == "" ]] && echo "Error: cannot get acr token." && exit 1
    # Get the tag, timestamp and digest from the same ACR entry.
    curl --silent -H "Accept: application/vnd.docker.distribution.manifest.v2+json" -H "Authorization: Bearer $acr_token" \
      "https://${acr}/acr/v1/${repo}/_tags?n=${ACR_MAX_RESULTS}" > /tmp/acr_repo.json
    if [[ -s /tmp/acr_repo.json ]]
    then
      acr_latest_prod=$(jp "tags[?starts_with(name, 'prod-')]|max_by([*], &lastUpdateTime)|[lastUpdateTime,name,digest]" < /tmp/acr_repo.json)
      if [[ "$acr_latest_prod" == "null" ]] || [[ "$acr_latest_prod" == "" ]]
      then
        echo "Error getting latest prod tag for ${repo} - empty response." && continue
      fi
    else
      echo "Error getting repository ${repo} - empty response." && continue
    fi
    acr_tag=$(echo "$acr_latest_prod" | jp -u '[1]')
    expected_image="${repo}:${acr_tag}"
    # A different tag already indicates drift. For matching tags, verify any pin too.
    if [ "$tagged_image" = "$expected_image" ] && [ "$image" != "$tagged_image" ]; then
      acr_digest=$(echo "$acr_latest_prod" | jp -u '[2]')
      if [ -z "$acr_digest" ] || [ "$acr_digest" = "null" ]; then
        echo "Error: missing ACR digest for $expected_image"
        continue
      fi
      expected_image="$expected_image@$acr_digest"
    fi
    if [ "$image" = "$expected_image" ]; then
      echo "ACR and AKS synced on tag $image"
      continue
    fi
    acr_date=$(echo "$acr_latest_prod" | jp -u '[0]')
    acr_ts=$(date -d $acr_date '+%s')
    # Allow time for the AKS rollout after the latest ACR tag is published.
    sync_time_diff=$(($now_ts - $acr_ts))
    if [ "$sync_time_diff" -gt "$rollout_grace_seconds" ]
    then
      slack_message="Warning: AKS cluster $aks_cluster is running $image instead of $expected_image ($acr_date)."
      echo "$slack_message"
      team_slack_channel=$(curl -k -H "Authorization: Bearer $sa_token" https://kubernetes.default.svc.cluster.local/api/v1/namespaces/${_ns} | jp -u 'metadata.labels.slackChannel')
      if [[ "$team_slack_channel" != "null" ]]
      then
        curl -X POST \
          -d "payload={\"channel\": \"#${team_slack_channel}\", \"username\": \"${aks_cluster}\", \"text\": \"${slack_message}\", \"icon_emoji\": \":${slack_icon}:\"}" \
          "$slack_webhook"
      else
        curl -X POST \
          -d "payload={\"channel\": \"#${slack_channel}\", \"username\": \"${aks_cluster}\", \"text\": \"${slack_message}\", \"icon_emoji\": \":${slack_icon}:\"}" \
          "$slack_webhook"
      fi
    fi
  done
done
