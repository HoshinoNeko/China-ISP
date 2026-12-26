#!/bin/bash

BASE_URL="${BASE_URL:-https://bgp.cheng.pet}"
HEARTBEAT_FILE="heartbeat"
PUBLISH_BRANCH="acl_publish"

fetchUrl() {
    curl --fail --silent --show-error --location \
        --retry 3 --retry-delay 10 --retry-connrefused \
        --connect-timeout 20 --max-time 180 \
        "$1"
}

processData() {
    local out_dir=$1
    local url="${BASE_URL}/${i}.txt"
    local raw_data

    if ! raw_data=$(fetchUrl "$url"); then
        echo "[WARN] Failed to fetch $url, skipping." >&2
        return 1
    fi

    if [ -z "$raw_data" ]; then
        echo "[WARN] Empty response from $url, skipping." >&2
        return 1
    fi

    local data
    data=$(printf '%s\n' "$raw_data" | sed 's/$/;/')
    data="acl ${name} {"$'\n'"${data}"$'\n'"};";

    printf '%s\n' "${data}" > "${out_dir}/${name}"
    echo "[INFO] Write ${i} to ${name} complete."
}

loopProcess() {
    declare -A ISP_MAP=(
        [china]=china_ipv4_acl
        [china6]=china_ipv6_acl
        [chinanet]=ctcc_ipv4_acl
        [chinanet6]=ctcc_ipv6_acl
        [unicom]=cucc_ipv4_acl
        [unicom6]=cucc_ipv6_acl
        [cmcc]=cmcc_ipv4_acl
        [cmcc6]=cmcc_ipv6_acl
        [cernet]=enet_ipv4_acl
        [cernet6]=enet_ipv6_acl
        [cstnet]=cstnet_ipv4_acl
        [cstnet6]=cstnet_ipv6_acl
        [drpeng]=drpeng_ipv4_acl
        #[drpeng6]=drpeng_ipv6_acl
    )

    local staging_dir failed
    if ! staging_dir=$(mktemp -d); then
        echo "[ERROR] Could not create staging directory." >&2
        return 1
    fi
    failed=0

    for i in "${!ISP_MAP[@]}"; do
        name="${ISP_MAP[$i]}"
        if ! processData "$staging_dir"; then
            failed=$((failed + 1))
        fi
    done

    if [ "$failed" -ne 0 ]; then
        echo "[ERROR] ${failed} ACL file(s) failed to update." >&2
        rm -rf "$staging_dir"
        return 1
    fi

    if ! mkdir -p China-ISP || ! cp -f "${staging_dir}/"* China-ISP/; then
        echo "[ERROR] Could not install the updated ACL files." >&2
        rm -rf "$staging_dir"
        return 1
    fi

    rm -rf "$staging_dir"
    echo "[INFO] All ACL files updated."
}

publishAclBranch() {
    local curr_date=$1
    local tmp_dir
    tmp_dir=$(mktemp -d)

    echo "[INFO] Publishing to ${PUBLISH_BRANCH}..."

    # 复制 ACL 文件和时间戳到临时目录
    cp China-ISP/* "${tmp_dir}/"
    echo "${curr_date}" > "${tmp_dir}/stats"

    # 用 git 的底层命令直接操作，不影响当前工作区
    local tree_hash commit_hash parent_hash

    # 把临时目录里的文件建成一个 git tree
    tree_hash=$(
        git hash-object -w "${tmp_dir}"/* | \
        paste - <(ls "${tmp_dir}") | \
        awk '{print "100644 blob " $1 "\t" $2}' | \
        git mktree
    )

    # 获取 acl_publish 的当前 HEAD 作为 parent（首次推送时为空）
    parent_hash=$(git ls-remote origin "${PUBLISH_BRANCH}" | awk '{print $1}')

    if [ -n "$parent_hash" ]; then
        commit_hash=$(git commit-tree "$tree_hash" \
            -p "$parent_hash" \
            -m "Published at $(date +'%Y-%m-%d %H:%M:%S')")
    else
        commit_hash=$(git commit-tree "$tree_hash" \
            -m "Published at $(date +'%Y-%m-%d %H:%M:%S')")
    fi

    git push origin "${commit_hash}:refs/heads/${PUBLISH_BRANCH}"

    rm -rf "${tmp_dir}"
    echo "[INFO] Published to ${PUBLISH_BRANCH} complete."
}

ensurePublishBranch() {
    local current_time remote_stats

    current_time=$(tr -d '[:space:]' < time 2>/dev/null)
    if [ -z "$current_time" ]; then
        echo "[WARN] time is empty; skipping publish branch check."
        return 0
    fi

    remote_stats=""
    if git fetch --quiet --depth=1 origin "${PUBLISH_BRANCH}" 2>/dev/null; then
        remote_stats=$(git show FETCH_HEAD:stats 2>/dev/null | tr -d '[:space:]')
    fi

    if [ "${remote_stats}" = "${current_time}" ]; then
        echo "[INFO] ${PUBLISH_BRANCH} is up to date."
        return 0
    fi

    echo "[INFO] ${PUBLISH_BRANCH} is out of date (remote: ${remote_stats:-missing}, current: ${current_time})."
    publishAclBranch "${current_time}"
}

commitAndPush() {
    local message=$1
    local attempt

    git add -A
    if git diff --cached --quiet; then
        echo "[INFO] No changes to commit."
        return 0
    fi

    git commit -m "$message"

    for attempt in 1 2 3; do
        if git push origin "HEAD:${DEPLOY_BRANCH}"; then
            echo "[INFO] Pushed changes to ${DEPLOY_BRANCH}."
            return 0
        fi
        echo "[WARN] git push failed (attempt ${attempt}/3)." >&2
        sleep 10
    done

    echo "[ERROR] Failed to push changes to ${DEPLOY_BRANCH}." >&2
    return 1
}

start() {
    local last_date
    last_date=$(cat time 2>/dev/null || echo 0)
    if ! [[ "$last_date" =~ ^[0-9]+$ ]]; then
        last_date=0
    fi

    local page_raw curr_date_str curr_date
    local update_ok=1
    local should_update=0

    if ! page_raw=$(fetchUrl "${BASE_URL}"); then
        echo "[ERROR] Failed to fetch ${BASE_URL}"
        update_ok=0
    else
        curr_date_str=$(grep -oP 'Update at:\s*<span>\K[^<]+' <<< "$page_raw" || true)
        if [ -z "$curr_date_str" ]; then
            echo "[ERROR] Could not parse update time from homepage."
            update_ok=0
        elif ! curr_date=$(date -d "$curr_date_str" +%s); then
            echo "[ERROR] Could not parse update time: ${curr_date_str}"
            update_ok=0
        else
            echo "[INFO] Remote updated at: $curr_date_str (${curr_date})"
            echo "[INFO] Local  last update: $last_date"

            if [ "$curr_date" -gt "$last_date" ]; then
                echo "[INFO] New data found! Process Start"
                if loopProcess; then
                    echo "$curr_date" > time
                    should_update=1
                else
                    echo "[ERROR] ACL update failed; will retry on the next run."
                    update_ok=0
                fi
            else
                echo "[INFO] No new data. Program will exit."
            fi
        fi
    fi

    # 每次运行都更新心跳文件并提交，避免仓库 60 天无活动后 schedule 被 GitHub 禁用
    date -u +%s > "${HEARTBEAT_FILE}"

    if [ -n "${GITHUB_TOKEN:-}" ]; then
        git config user.name "${COMMIT_USER}"
        git config user.email "${COMMIT_EMAIL}"

        local commit_message
        if [ "$should_update" -eq 1 ]; then
            commit_message="Updated by Actions at $(date +'%Y-%m-%d %H:%M:%S')"
        else
            commit_message="Keepalive by Actions at $(date +'%Y-%m-%d %H:%M:%S')"
        fi

        commitAndPush "$commit_message"
        ensurePublishBranch
    else
        echo "[INFO] Process End"
    fi

    if [ "$update_ok" -ne 1 ]; then
        return 1
    fi
}

start
