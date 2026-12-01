#!/bin/bash

set -euo pipefail


############################################
# Base Config
############################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-${SCRIPT_DIR}/.harbor-migration.conf}"

HARBOR_URL=""
HARBOR_REGISTRY=""
HARBOR_TLS_VERIFY=""
HARBOR_USER=""
HARBOR_PASS=""

JPD_URL=""
JPD_REGISTRY=""
JPD_TLS_VERIFY=""
JPD_USER=""
JPD_PASSWORD=""
JPD_ACCESS_TOKEN=""
ART_URL=""
ART_USER=""
ART_PASS=""
ART_ACCESS_TOKEN=""

PAGE_SIZE="${PAGE_SIZE:-100}"
DRY_RUN="${DRY_RUN:-false}"
DEFAULT_PASSWORD="${DEFAULT_PASSWORD:-Abcd1234!}"
ROBOT_GROUP="${ROBOT_GROUP:-harbor-robot-accounts}"
ROBOT_USERNAME_MODE="${ROBOT_USERNAME_MODE:-preserve}"


############################################
# Argument Check
############################################

usage()
{
    echo "Usage:"
    echo "$0 config"
    echo "$0 mi project1,project2"
    echo "$0 mi --permissions-only project1,project2"
    echo "$0 ms"
    echo "$0 ms user USERNAME"
    echo "$0 ms project [--noskip] PROJECT"
}


if [ $# -eq 0 ] || [ -z "${1:-}" ]
then

    usage
    exit 1

fi


COMMAND=$1
shift


if [ "${COMMAND}" = "config" ] && [ $# -ne 0 ]
then

    usage
    exit 1

fi


############################################
# Log
############################################

LOG_DIR="${LOG_DIR:-./logs/harbor-migration}"
mkdir -p "${LOG_DIR}"

SUCCESS_LOG="${LOG_DIR}/success.log"
FAILED_LOG="${LOG_DIR}/failed.log"
HELM_SUCCESS_LOG="${LOG_DIR}/helm-success.log"
HELM_FAILED_LOG="${LOG_DIR}/helm-failed.log"
IDENTITY_SUCCESS_LOG="${LOG_DIR}/identity-success.log"
IDENTITY_FAILED_LOG="${LOG_DIR}/identity-failed.log"
IDENTITY_SKIPPED_LOG="${LOG_DIR}/identity-skipped.log"
IDENTITY_EXISTING_LOG="${LOG_DIR}/identity-existing.log"
IDENTITY_PERF_LOG="${LOG_DIR}/identity-performance.log"


if [[ "${COMMAND}" != mi || "${1:-}" != --permissions-only ]]; then
    : > "${SUCCESS_LOG}"
    : > "${FAILED_LOG}"
    : > "${HELM_SUCCESS_LOG}"
    : > "${HELM_FAILED_LOG}"
    : > "${IDENTITY_SUCCESS_LOG}"
    : > "${IDENTITY_FAILED_LOG}"
    : > "${IDENTITY_SKIPPED_LOG}"
    : > "${IDENTITY_EXISTING_LOG}"
    : > "${IDENTITY_PERF_LOG}"
fi



############################################
# Dependency Check
############################################

check_commands()
{
for cmd in "$@"
do

    if ! command -v "${cmd}" >/dev/null 2>&1
    then
        echo "ERROR: ${cmd} not found"
        exit 1
    fi

done
}


############################################
# Config Helpers
############################################

normalize_host()
{
value=$1

value="${value#http://}"
value="${value#https://}"
value="${value%%/*}"
value="${value%/}"

echo "${value}"
}


normalize_base_url()
{
value=$1
default_scheme=${2:-http}

value="${value%/}"

if [[ "${value}" == http://* ]]
then
    scheme="http"
    value="${value#http://}"
elif [[ "${value}" == https://* ]]
then
    scheme="https"
    value="${value#https://}"
else
    scheme="${default_scheme}"
fi

value="${value%%/*}"
value="${value%/}"

echo "${scheme}://${value}"
}


tls_verify_for_url()
{
value=$1

if [[ "${value}" == http://* ]]
then
    echo "false"
else
    echo "true"
fi
}


urlencode()
{
    jq -rn --arg value "$1" '$value|@uri'
}


load_config()
{
if [ ! -f "${CONFIG_FILE}" ]
then
    echo "ERROR: 未发现认证配置，请先执行: $0 config"
    exit 1
fi

# shellcheck disable=SC1090
source "${CONFIG_FILE}"

HARBOR_URL=$(normalize_base_url "${HARBOR_URL}" "https")
HARBOR_REGISTRY=$(normalize_host "${HARBOR_URL}")
HARBOR_TLS_VERIFY=$(tls_verify_for_url "${HARBOR_URL}")
JPD_URL=$(normalize_base_url "${JPD_URL}" "http")
JPD_REGISTRY=$(normalize_host "${JPD_URL}")
JPD_TLS_VERIFY=$(tls_verify_for_url "${JPD_URL}")
ART_URL="${JPD_URL}"
ART_USER="${JPD_USER}"
ART_PASS="${JPD_PASSWORD}"
ART_ACCESS_TOKEN="${JPD_ACCESS_TOKEN:-}"

if [ -z "${HARBOR_URL}" ] || [ -z "${HARBOR_REGISTRY}" ] || [ -z "${HARBOR_USER}" ] || [ -z "${HARBOR_PASS}" ] \
   || [ -z "${JPD_URL}" ] || [ -z "${JPD_REGISTRY}" ] || [ -z "${JPD_USER}" ] || [ -z "${JPD_PASSWORD}" ]
then
    echo "ERROR: 认证配置不完整，请重新执行: $0 config"
    exit 1
fi
}


read_required()
{
var_name=$1
prompt=$2
secret=${3:-false}
value=""

while [ -z "${value}" ]
do
    if [ "${secret}" = "true" ]
    then
        read -r -s -p "${prompt}: " value
        echo >&2
    else
        read -r -p "${prompt}: " value
    fi
done

printf -v "${var_name}" '%s' "${value}"
}


validate_harbor_auth()
{
url=$(normalize_base_url "$1" "https")
user=$2
pass=$3

code=$(curl -sk \
-u "${user}:${pass}" \
-o /dev/null \
-w "%{http_code}" \
"${url}/api/v2.0/projects?page=1&page_size=1")

[ "${code}" = "200" ]
}


validate_jpd_auth()
{
url=$(normalize_base_url "$1" "http")
user=$2
pass=$3

code=$(curl -sk \
-u "${user}:${pass}" \
-o /dev/null \
-w "%{http_code}" \
"${url}/artifactory/api/system/ping")

[ "${code}" = "200" ]
}


validate_jpd_access_token()
{
url=$(normalize_base_url "$1" "http")
token=$2
user=$3
encoded_user=$(urlencode "${user}")

code=$(curl -sk \
-H "Authorization: Bearer ${token}" \
-o /dev/null \
-w "%{http_code}" \
"${url}/access/api/v2/users?username=${encoded_user}")

[ "${code}" = "200" ]
}


show_jpd_auth_debug()
{
url=$(normalize_base_url "$1" "http")
user=$2
pass=$3

echo "JPD 认证检查地址: ${url}/artifactory/api/system/ping"
echo "JPD Basic 认证 HTTP 状态:"

curl -sk \
-u "${user}:${pass}" \
-o /dev/null \
-w "HTTP_CODE=%{http_code}\n" \
"${url}/artifactory/api/system/ping"

echo "JPD 匿名访问 HTTP 状态:"

curl -sk \
-o /dev/null \
-w "HTTP_CODE=%{http_code}\n" \
"${url}/artifactory/api/system/ping"

echo "JPD 响应头:"

curl -skI \
-u "${user}:${pass}" \
"${url}/artifactory/api/system/ping" \
| sed -n '1,12p'

echo "请手工验证:"
echo "curl -i -u '${user}:<JPD_PASSWORD>' '${url}/artifactory/api/system/ping'"
}


save_config()
{
tmp_file="${CONFIG_FILE}.tmp"

umask 077
{
    printf 'HARBOR_URL=%q\n' "${HARBOR_URL}"
    printf 'HARBOR_USER=%q\n' "${HARBOR_USER}"
    printf 'HARBOR_PASS=%q\n' "${HARBOR_PASS}"
    printf 'JPD_URL=%q\n' "${JPD_URL}"
    printf 'JPD_USER=%q\n' "${JPD_USER}"
    printf 'JPD_PASSWORD=%q\n' "${JPD_PASSWORD}"
    printf 'JPD_ACCESS_TOKEN=%q\n' "${JPD_ACCESS_TOKEN}"
} > "${tmp_file}"

mv "${tmp_file}" "${CONFIG_FILE}"
chmod 600 "${CONFIG_FILE}"
}


run_config()
{
check_commands curl jq

echo "配置 Harbor 认证"

read_required HARBOR_URL "HARBOR_URL"
HARBOR_URL=$(normalize_base_url "${HARBOR_URL}" "https")
HARBOR_REGISTRY=$(normalize_host "${HARBOR_URL}")
HARBOR_TLS_VERIFY=$(tls_verify_for_url "${HARBOR_URL}")
read_required HARBOR_USER "HARBOR_USER"
read_required HARBOR_PASS "HARBOR_PASS" true

if ! validate_harbor_auth "${HARBOR_URL}" "${HARBOR_USER}" "${HARBOR_PASS}"
then
    echo "harbor连接认证失败"
    exit 1
fi

echo "Harbor 认证成功"
echo
echo "配置 JPD 认证"

read_required JPD_URL "JPD_URL"
JPD_URL=$(normalize_base_url "${JPD_URL}" "http")
JPD_REGISTRY=$(normalize_host "${JPD_URL}")
JPD_TLS_VERIFY=$(tls_verify_for_url "${JPD_URL}")
read_required JPD_USER "JPD_USER"
read_required JPD_PASSWORD "JPD_PASSWORD" true

if ! validate_jpd_auth "${JPD_URL}" "${JPD_USER}" "${JPD_PASSWORD}"
then
    show_jpd_auth_debug "${JPD_URL}" "${JPD_USER}" "${JPD_PASSWORD}"
    echo "jfrog连接认证失败"
    exit 1
fi

echo "JFrog Basic 认证成功"

read_required JPD_ACCESS_TOKEN "JPD_ACCESS_TOKEN" true

if ! validate_jpd_access_token "${JPD_URL}" "${JPD_ACCESS_TOKEN}" "${JPD_USER}"
then
    echo "JPD Access Token 认证失败"
    exit 1
fi

echo "JFrog Access Token 认证成功"

save_config

echo "config成功: ${CONFIG_FILE}"
}


if [ "${COMMAND}" = "config" ]
then
    run_config
    exit 0
fi


case "${COMMAND}" in
    mi|ms)
        ;;
    *)
        usage
        exit 1
        ;;
esac


load_config


############################################
# Create Artifactory OCI Local Repo
############################################

create_art_repo()
{

local repo=$1 code


echo "[CHECK] Artifactory repository ${repo}"



code=$(curl -sk \
-u "${ART_USER}:${ART_PASS}" \
-o /dev/null \
-w "%{http_code}" \
"${ART_URL}/artifactory/api/repositories/${repo}")



if [ "${code}" == "200" ]
then

    echo "[SKIP] ${repo} already exists"

    return

fi



echo "[CREATE] OCI local repository ${repo}"



if ! curl -fsk \
-u "${ART_USER}:${ART_PASS}" \
-X PUT \
-H "Content-Type: application/json" \
"${ART_URL}/artifactory/api/repositories/${repo}" \
-d '{"rclass":"local","packageType":"oci"}'; then
    echo "ERROR: failed to create repository ${repo}" >&2
    return 1
fi
echo

}


############################################
# Get Harbor Projects
# Support >100
############################################

get_projects()
{

page=1
page_size=100


while true
do


data=$(curl -sk \
-u "${HARBOR_USER}:${HARBOR_PASS}" \
"${HARBOR_URL}/api/v2.0/projects?page=${page}&page_size=${page_size}")



if echo "${data}" | jq -e '.errors' >/dev/null 2>&1
then

    echo "${data}" >&2
    exit 1

fi



count=$(echo "${data}" | jq length)



if [ "${count}" -eq 0 ]
then
    break
fi



echo "${data}" \
| jq -r '.[].name'



if [ "${count}" -lt "${page_size}" ]
then
    break
fi



page=$((page+1))


done

}



############################################
# Check Project Exists
############################################

check_project()
{

target=$1


projects=$(get_projects)


if ! echo "${projects}" | grep -qx "${target}"
then

    echo
    echo "ERROR: 没有此项目: ${target}"
    echo

    exit 1

fi


}



############################################
# Get Harbor Repository
# Support >100
############################################

get_repositories()
{

project=$1

page=1
page_size=100



while true
do


data=$(curl -fsk \
-u "${HARBOR_USER}:${HARBOR_PASS}" \
"${HARBOR_URL}/api/v2.0/projects/${project}/repositories?page=${page}&page_size=${page_size}") || return 1



if ! echo "${data}" | jq -e 'type == "array"' >/dev/null 2>&1
then

    echo "ERROR: invalid Harbor response for ${project}: ${data}" >&2
    return 1

fi



count=$(echo "${data}" | jq length)



if [ "${count}" -eq "0" ]
then
    break
fi



echo "${data}" \
| jq -r '.[].name'



if [ "${count}" -lt "${page_size}" ]
then
    break
fi



page=$((page+1))


done

}



############################################
# Get Harbor Tags
############################################

get_tags()
{

project=$1
repo=$2



repo_name=$(echo "${repo#*/}" | sed 's#/#%252F#g')



page=1
page_size=100



while true
do


data=$(curl -fsk \
-u "${HARBOR_USER}:${HARBOR_PASS}" \
"${HARBOR_URL}/api/v2.0/projects/${project}/repositories/${repo_name}/artifacts?page=${page}&page_size=${page_size}&with_tag=true") || return 1



if ! echo "${data}" | jq -e 'type == "array"' >/dev/null 2>&1
then

    echo "ERROR: invalid Harbor response for ${project}: ${data}" >&2
    return 1

fi



count=$(echo "${data}" | jq length)



if [ "${count}" -eq "0" ]
then
    break
fi



echo "${data}" \
| jq -r '
if type=="array"
then
    .[]
    |select(.tags!=null)
    |.tags[].name
else
    empty
end
'



if [ "${count}" -lt "${page_size}" ]
then
    break
fi



page=$((page+1))


done

}


############################################
# Get Harbor Helm Charts
############################################

get_helm_charts()
{

project=$1

page=1
page_size=100



while true
do


http_request GET "${HARBOR_URL}/api/chartrepo/${project}/charts?page=${page}&page_size=${page_size}" \
    "${HARBOR_USER}" "${HARBOR_PASS}"
# Harbor deployments without ChartMuseum may return 404.
if [ "${HTTP_CODE}" = 404 ] && [ "${page}" -eq 1 ]; then
    return 0
fi
data=${HTTP_BODY}
if [ "${HTTP_CODE}" != 200 ] || ! jq -e 'type == "array"' <<< "${data}" >/dev/null; then
    echo "ERROR: cannot list Helm charts for ${project} (HTTP ${HTTP_CODE})" >&2
    return 1
fi

count=$(echo "${data}" | jq length)



if [ "${count}" -eq "0" ]
then
    break
fi



echo "${data}" \
| jq -r '.[].name'



if [ "${count}" -lt "${page_size}" ]
then
    break
fi



page=$((page+1))


done

}


############################################
# Get Harbor Helm Chart Versions
############################################

get_helm_chart_versions()
{

project=$1
chart=$2



data=$(harbor_get_page "${HARBOR_URL}/api/chartrepo/${project}/charts/${chart}") || return 1
jq -r '
if type == "array" then
    .[] | (.version // .metadata.version // empty)
elif type == "object" and (.versions? | type == "array") then
    .versions[] | (.version // .metadata.version // empty)
else
    error("invalid Helm chart versions response")
end
' <<< "${data}"

}


############################################
# Identity Migration Helpers
############################################

identity_log_success()
{
    local message=$*
    echo "$(date '+%F %T') SUCCESS ${message}" >> "${IDENTITY_SUCCESS_LOG}"
}


identity_log_failed()
{
    local message=$*
    echo "$(date '+%F %T') FAILED ${message}" >> "${IDENTITY_FAILED_LOG}"
}


identity_log_skipped()
{
    local message=$*
    echo "$(date '+%F %T') SKIPPED ${message}" >> "${IDENTITY_SKIPPED_LOG}"
}


identity_log_existing()
{
    local message=$*
    echo "$(date '+%F %T') EXISTS ${message}" >> "${IDENTITY_EXISTING_LOG}"
    identity_log_skipped "${message}"
}


normalize_username()
{
    local value

    if [ $# -gt 0 ]
    then
        value=$1
    else
        value=$(cat)
    fi

    echo "${value}" \
    | tr '[:upper:]' '[:lower:]' \
    | sed 's/[^a-z0-9._@-]/_/g'
}


valid_email()
{
    local value=$1

    [[ "${value}" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]
}


fallback_email()
{
    local username=$1

    echo "$(normalize_username "${username}")@harbor.local"
}


robot_jfrog_username()
{
    local harbor_name=$1

    if [ "${ROBOT_USERNAME_MODE}" = "normalize" ]
    then
        normalize_username "${harbor_name}"
    else
        echo "${harbor_name}"
    fi
}


permission_target_name()
{
    local project=$1
    local username=$2

    echo "harbor-${project}-${username}" \
    | normalize_username \
    | cut -c1-64
}


# Performance output goes to stderr because API functions return JSON on stdout.
identity_perf()
{
    [ "${COMMAND}" = "ms" ] || return 0
    local line
    line="$(date '+%F %T') [PERF] $*"
    printf '%s\n' "${line}" | tee -a "${IDENTITY_PERF_LOG}" >&2
}

http_request()
{
    local method=$1
    local url=$2
    local auth_user=$3
    local auth_pass=$4
    local data=${5:-}
    local tmp_body request_result request_path
    request_path=${url%%\?*}
    identity_perf "HTTP start method=${method} endpoint=${request_path}"

    tmp_body=$(mktemp)

    if [ -n "${data}" ]
    then
        request_result=$(curl -sk \
            -u "${auth_user}:${auth_pass}" \
            -X "${method}" \
            -H "Content-Type: application/json" \
            -o "${tmp_body}" \
            -w "%{http_code} %{time_total}" \
            "${url}" \
            -d "${data}")
    else
        request_result=$(curl -sk \
            -u "${auth_user}:${auth_pass}" \
            -X "${method}" \
            -o "${tmp_body}" \
            -w "%{http_code} %{time_total}" \
            "${url}")
    fi

    HTTP_CODE=${request_result%% *}
    identity_perf "HTTP done method=${method} endpoint=${request_path} status=${HTTP_CODE} duration_s=${request_result#* }"
    HTTP_BODY=$(cat "${tmp_body}")
    rm -f "${tmp_body}"
}


harbor_get_page()
{
    local url=$1

    http_request "GET" "${url}" "${HARBOR_USER}" "${HARBOR_PASS}"

    if echo "${HTTP_BODY}" | jq -e '.errors' >/dev/null 2>&1
    then
        echo "${HTTP_BODY}" >&2
        return 1
    fi

    if [[ "${HTTP_CODE}" != 2[0-9][0-9] ]]
    then
        echo "ERROR: Harbor API returned HTTP ${HTTP_CODE}: ${url}" >&2
        echo "${HTTP_BODY}" >&2
        return 1
    fi

    echo "${HTTP_BODY}"
}


art_request()
{
    local method=$1
    local path=$2
    local payload=${3:-}

    if [ "${DRY_RUN}" = "true" ]
    then
        echo "[DRY-RUN] ${method} ${ART_URL}${path}"
        if [ -n "${payload}" ]
        then
            echo "${payload}" | jq .
        fi
        if [ "${method}" = "GET" ]
        then
            HTTP_CODE=404
        else
            HTTP_CODE=201
        fi
        HTTP_BODY=""
        return
    fi

    http_request "${method}" "${ART_URL}${path}" "${ART_USER}" "${ART_PASS}" "${payload}"
}


access_request()
{
    local method=$1
    local path=$2
    local payload=${3:-}
    local tmp_body request_result request_path
    request_path=${path%%\?*}

    if [ "${DRY_RUN}" = "true" ]
    then
        echo "[DRY-RUN] ${method} ${ART_URL}${path}"
        if [ -n "${payload}" ]
        then
            echo "${payload}" | jq .
        fi
        if [ "${method}" = "GET" ]
        then
            HTTP_CODE=200
            HTTP_BODY='{"users":[]}'
        else
            HTTP_CODE=201
            HTTP_BODY=""
        fi
        return
    fi

    if [ -z "${ART_ACCESS_TOKEN}" ]
    then
        HTTP_CODE=401
        HTTP_BODY="JPD_ACCESS_TOKEN is empty, please run: $0 config"
        return
    fi

    identity_perf "HTTP start method=${method} endpoint=${ART_URL}${request_path}"
    tmp_body=$(mktemp)

    if [ -n "${payload}" ]
    then
        request_result=$(curl -sk \
            -X "${method}" \
            -H "Authorization: Bearer ${ART_ACCESS_TOKEN}" \
            -H "Content-Type: application/json" \
            -o "${tmp_body}" \
            -w "%{http_code} %{time_total}" \
            "${ART_URL}${path}" \
            -d "${payload}")
    else
        request_result=$(curl -sk \
            -X "${method}" \
            -H "Authorization: Bearer ${ART_ACCESS_TOKEN}" \
            -o "${tmp_body}" \
            -w "%{http_code} %{time_total}" \
            "${ART_URL}${path}")
    fi

    HTTP_CODE=${request_result%% *}
    identity_perf "HTTP done method=${method} endpoint=${ART_URL}${request_path} status=${HTTP_CODE} duration_s=${request_result#* }"
    HTTP_BODY=$(cat "${tmp_body}")
    rm -f "${tmp_body}"
}


get_harbor_users()
{
    local page=1
    local data
    local count

    while true
    do
        data=$(harbor_get_page "${HARBOR_URL}/api/v2.0/users?page=${page}&page_size=${PAGE_SIZE}")
        count=$(echo "${data}" | jq length)

        if [ "${count}" -eq 0 ]
        then
            break
        fi

        echo "${data}" | jq -c '.[]'

        if [ "${count}" -lt "${PAGE_SIZE}" ]
        then
            break
        fi

        page=$((page+1))
    done
}


# Query only matching Harbor users. Retain exact matching and pagination because
# Harbor versions and proxies can return broader results for a query.
get_harbor_user_by_name()
{
    local username=$1 query page=1 data count
    query=$(urlencode "username=${username}")
    while true; do
        data=$(harbor_get_page "${HARBOR_URL}/api/v2.0/users?q=${query}&page=${page}&page_size=${PAGE_SIZE}") || return 1
        if ! echo "${data}" | jq -e 'type == "array"' >/dev/null; then
            echo "ERROR: invalid Harbor users response" >&2
            return 1
        fi
        count=$(echo "${data}" | jq length)
        echo "${data}" | jq -c --arg username "${username}" '.[] | select(.username == $username)'
        [ "${count}" -lt "${PAGE_SIZE}" ] && break
        page=$((page+1))
    done
}


get_harbor_usergroups()
{
    local page=1
    local data
    local count

    while true
    do
        data=$(harbor_get_page "${HARBOR_URL}/api/v2.0/usergroups?page=${page}&page_size=${PAGE_SIZE}")
        count=$(echo "${data}" | jq length)

        if [ "${count}" -eq 0 ]
        then
            break
        fi

        echo "${data}" | jq -c '.[]'

        if [ "${count}" -lt "${PAGE_SIZE}" ]
        then
            break
        fi

        page=$((page+1))
    done
}


identity_get_harbor_projects()
{
    local page=1
    local data
    local count

    while true
    do
        data=$(harbor_get_page "${HARBOR_URL}/api/v2.0/projects?page=${page}&page_size=${PAGE_SIZE}")
        count=$(echo "${data}" | jq length)

        if [ "${count}" -eq 0 ]
        then
            break
        fi

        echo "${data}" | jq -r '.[].name'

        if [ "${count}" -lt "${PAGE_SIZE}" ]
        then
            break
        fi

        page=$((page+1))
    done
}


get_harbor_system_robots()
{
    local page=1
    local data
    local count

    while true
    do
        data=$(harbor_get_page "${HARBOR_URL}/api/v2.0/robots?page=${page}&page_size=${PAGE_SIZE}")
        count=$(echo "${data}" | jq length)

        if [ "${count}" -eq 0 ]
        then
            break
        fi

        echo "${data}" | jq -c '.[]'

        if [ "${count}" -lt "${PAGE_SIZE}" ]
        then
            break
        fi

        page=$((page+1))
    done
}


get_harbor_project_robots()
{
    local project=$1
    local encoded_project
    local page=1
    local data
    local count
    encoded_project=$(urlencode "${project}")

    while true
    do
        data=$(harbor_get_page "${HARBOR_URL}/api/v2.0/projects/${encoded_project}/robots?page=${page}&page_size=${PAGE_SIZE}")
        count=$(echo "${data}" | jq length)

        if [ "${count}" -eq 0 ]
        then
            break
        fi

        echo "${data}" | jq -c '.[]'

        if [ "${count}" -lt "${PAGE_SIZE}" ]
        then
            break
        fi

        page=$((page+1))
    done
}


create_jfrog_group()
{
    local name=$1
    local description=${2:-"Migrated from Harbor"}
    local encoded_name
    local payload
    encoded_name=$(urlencode "${name}")

    payload=$(jq -n \
        --arg description "${description}" \
        '{
            description: $description,
            autoJoin: false,
            adminPrivileges: false
        }')

    echo "[GROUP] ${name}"

    art_request "GET" "/artifactory/api/security/groups/${encoded_name}"

    if [ "${HTTP_CODE}" = "200" ]
    then
        echo "[SKIP] Artifactory group already exists, skip migration: ${name}"
        identity_log_existing "group ${name} already exists in Artifactory"
        return
    fi

    if [ "${HTTP_CODE}" != "404" ]
    then
        echo "ERROR: check group failed: ${name}, HTTP ${HTTP_CODE}" >&2
        echo "${HTTP_BODY}" >&2
        identity_log_failed "check group ${name} http=${HTTP_CODE}"
        return
    fi

    art_request "PUT" "/artifactory/api/security/groups/${encoded_name}" "${payload}"

    case "${HTTP_CODE}" in
        200|201)
            identity_log_success "group ${name}"
            ;;
        *)
            echo "ERROR: create group failed: ${name}, HTTP ${HTTP_CODE}" >&2
            echo "${HTTP_BODY}" >&2
            identity_log_failed "group ${name} http=${HTTP_CODE}"
            ;;
    esac
}


create_jfrog_user()
{
    local type=$1
    local harbor_name=$2
    local jfrog_username=$3
    local email=$4
    local password=$5
    local admin=$6
    local disable_ui_access=$7
    local groups_json=$8
    local query_username
    local payload
    local user_exists
    query_username=$(urlencode "${jfrog_username}")
    LAST_CREATE_STATUS="failed"

    payload=$(jq -n \
        --arg username "${jfrog_username}" \
        --arg email "${email}" \
        --arg password "${password}" \
        --argjson admin "${admin}" \
        --argjson disable_ui_access "${disable_ui_access}" \
        --argjson groups "${groups_json}" \
        '{
            username: $username,
            email: $email,
            password: $password,
            admin: $admin,
            profile_updatable: true,
            disable_ui_access: $disable_ui_access,
            groups: $groups,
            internal_password_disabled: false
        }')

    echo "[USER] ${jfrog_username}"

    access_request "GET" "/access/api/v2/users?username=${query_username}"

    if [ "${HTTP_CODE}" = "200" ]
    then
        user_exists=$(echo "${HTTP_BODY}" | jq -e --arg username "${jfrog_username}" '
            if type=="object" and (.users? | type=="array")
            then any(.users[]; .username == $username)
            elif type=="array"
            then any(.[]; .username == $username)
            elif type=="object" and (.username? == $username)
            then true
            else false
            end
        ' >/dev/null 2>&1 && echo "true" || echo "false")

        if [ "${user_exists}" = "true" ]
        then
            echo "[SKIP] JFrog user already exists, skip migration: ${jfrog_username}"
            identity_log_existing "${type} ${harbor_name} -> ${jfrog_username} already exists in JFrog"
            LAST_CREATE_STATUS="skipped"
            return
        fi
    fi

    if [ "${HTTP_CODE}" != "200" ]
    then
        echo "ERROR: check user failed: ${jfrog_username}, HTTP ${HTTP_CODE}" >&2
        echo "${HTTP_BODY}" >&2
        identity_log_failed "check user ${type} ${harbor_name} -> ${jfrog_username} http=${HTTP_CODE}"
        LAST_CREATE_STATUS="failed"
        return
    fi

    access_request "POST" "/access/api/v2/users" "${payload}"

    case "${HTTP_CODE}" in
        200|201|409)
            if [ "${HTTP_CODE}" = "409" ]
            then
                echo "[SKIP] JFrog user already exists, skip migration: ${jfrog_username}"
                identity_log_existing "${type} ${harbor_name} -> ${jfrog_username} already exists in JFrog"
                LAST_CREATE_STATUS="skipped"
                return
            fi
            identity_log_success "${type} ${harbor_name} -> ${jfrog_username}"
            LAST_CREATE_STATUS="created"
            ;;
        *)
            echo "ERROR: create user failed: ${jfrog_username}, HTTP ${HTTP_CODE}" >&2
            echo "${HTTP_BODY}" >&2
            identity_log_failed "${type} ${harbor_name} -> ${jfrog_username} http=${HTTP_CODE}"
            LAST_CREATE_STATUS="failed"
            ;;
    esac
}


harbor_robot_permissions_for_project()
{
    local robot=$1
    local project=$2

    echo "${robot}" | jq -c --arg project "${project}" '
        def norm:
            tostring
            | ascii_downcase
            | gsub("[ _]"; "-");

        def mapped_permission:
            (.resource // "" | norm) as $resource
            | (.action // "" | norm) as $action
            | if ($resource | test("scan")) and $action == "create" then "managedXrayMeta"
              elif ($resource | test("artifact-label|label")) and $action == "create" then "annotate"
              elif ($resource | test("helm-chart-version")) and $action == "create" then "write"
              elif ($resource | test("helm-chart-version")) and $action == "delete" then "delete"
              elif ($resource | test("helm-chart")) and ($action == "read" or $action == "pull") then "read"
              elif ($resource | test("tag")) and $action == "create" then "write"
              elif ($resource | test("tag")) and $action == "delete" then "delete"
              elif ($resource | test("artifact|repository")) and $action == "pull" then "read"
              elif ($resource | test("artifact|repository")) and $action == "push" then "write"
              elif ($resource | test("artifact|repository")) and $action == "delete" then "delete"
              else empty
              end;

        [
            .permissions[]?
            | select((.namespace // $project) == $project)
            | .access[]?
            | mapped_permission
        ]
        | unique
    '
}


harbor_robot_permission_projects()
{
    local robot=$1

    echo "${robot}" | jq -r '
        [
            .permissions[]?
            | .namespace // empty
        ]
        | unique
        | .[]
    '
}


create_jfrog_permission_target()
{
    local project=$1
    local jfrog_username=$2
    local permissions_json=$3
    local permission_name
    local encoded_permission_name
    local payload
    local repo_target

    # 判断 project 是否为 *，如果是则替换为 ANY
    if [ "${project}" = "*" ]; then
        repo_target="ANY"
    else
        repo_target="${project}"
    fi

    permission_name=$(permission_target_name "${project}" "${jfrog_username}")
    encoded_permission_name=$(urlencode "${permission_name}")

    payload=$(jq -n \
        --arg name "${permission_name}" \
        --arg repo "${repo_target}" \
        --arg username "${jfrog_username}" \
        --argjson permissions "${permissions_json}" \
        '{
            name: $name,
            repo: {
                repositories: [$repo],
                "include-patterns": ["**"],
                "exclude-patterns": [],
                actions: {
                    users: {
                        ($username): $permissions
                    },
                    groups: {}
                }
            }
        }')

    echo "[PERMISSION] ${permission_name}: ${repo_target} -> ${jfrog_username} ${permissions_json}"
    art_request "PUT" "/artifactory/api/v2/security/permissions/${encoded_permission_name}" "${payload}"

    case "${HTTP_CODE}" in
        200|201)
            identity_log_success "permission ${permission_name} repo=${repo_target} user=${jfrog_username} permissions=${permissions_json}"
            ;;
        *)
            echo "ERROR: create permission target failed: ${permission_name}, HTTP ${HTTP_CODE}" >&2
            echo "${HTTP_BODY}" >&2
            identity_log_failed "permission ${permission_name} repo=${repo_target} user=${jfrog_username} http=${HTTP_CODE}"
            ;;
    esac
}


migrate_robot_permissions_for_project()
{
    local project=$1
    local harbor_name=$2
    local jfrog_username=$3
    local robot=$4
    local permissions_json
    local permission_count

    permissions_json=$(harbor_robot_permissions_for_project "${robot}" "${project}")
    permission_count=$(echo "${permissions_json}" | jq length)

    if [ "${permission_count}" -eq 0 ]
    then
        echo "[SKIP] no mappable permissions: ${project}/${harbor_name}"
        identity_log_skipped "no mappable permissions project=${project} robot=${harbor_name}"
        return
    fi

    create_jfrog_permission_target "${project}" "${jfrog_username}" "${permissions_json}"
}


migrate_groups()
{
    echo
    echo "================================="
    echo "Migrate Harbor User Groups"
    echo "================================="

    create_jfrog_group "${ROBOT_GROUP}" "Harbor robot accounts migrated as JFrog service users"

    get_harbor_usergroups | while read -r group
    do
        group_name=$(echo "${group}" | jq -r '.group_name // .name // empty')
        group_type=$(echo "${group}" | jq -r '.group_type // empty')
        ldap_group_dn=$(echo "${group}" | jq -r '.ldap_group_dn // empty')

        if [ -z "${group_name}" ] && [ -n "${ldap_group_dn}" ]
        then
            group_name=$(echo "${ldap_group_dn}" | sed -n 's/^[cC][nN]=\([^,]*\).*/\1/p')
        fi

        if [ -z "${group_name}" ]
        then
            echo "[SKIP] Harbor group without group_name: ${group}"
            identity_log_skipped "harbor group without group_name"
            continue
        fi

        create_jfrog_group "${group_name}" "Migrated from Harbor user group type=${group_type}"
    done
}


migrate_users()
{
    echo
    echo "================================="
    echo "Migrate Harbor Users"
    echo "================================="

    get_harbor_users | while read -r user
    do
        username=$(echo "${user}" | jq -r '.username // empty')
        email=$(echo "${user}" | jq -r '.email // empty')
        sysadmin=$(echo "${user}" | jq -r 'if (.sysadmin // false) then "true" else "false" end')

        if [ -z "${username}" ]
        then
            echo "[SKIP] Harbor user without username: ${user}"
            identity_log_skipped "harbor user without username"
            continue
        fi

        if [ -z "${email}" ] || [ "${email}" = "null" ] || ! valid_email "${email}"
        then
            echo "[INFO] invalid or empty email for ${username}: ${email}, use fallback email"
            email=$(fallback_email "${username}")
        fi

        create_jfrog_user "user" "${username}" "${username}" "${email}" "${DEFAULT_PASSWORD}" "${sysadmin}" "false" "[]"
    done
}


migrate_system_robots()
{
    echo
    echo "================================="
    echo "Migrate Harbor System Robot Accounts"
    echo "================================="

    get_harbor_system_robots | while read -r robot
    do
        harbor_name=$(echo "${robot}" | jq -r '.name // empty')

        if [ -z "${harbor_name}" ]
        then
            echo "[SKIP] Harbor system robot without name: ${robot}"
            identity_log_skipped "system robot without name"
            continue
        fi

        jfrog_username=$(robot_jfrog_username "${harbor_name}")
        email="$(normalize_username "${jfrog_username}")@harbor-robot.local"
        groups_json=$(jq -n --arg group "${ROBOT_GROUP}" '[$group]')

        create_jfrog_user "system-robot" "${harbor_name}" "${jfrog_username}" "${email}" "${DEFAULT_PASSWORD}" "false" "true" "${groups_json}"

        if [ "${LAST_CREATE_STATUS}" = "failed" ]
        then
            echo "[SKIP] user create/check failed, skip permissions: ${jfrog_username}"
            identity_log_skipped "skip permissions because user create/check failed: ${jfrog_username}"
            continue
        fi

        harbor_robot_permission_projects "${robot}" | while read -r project
        do
            if [ -n "${project}" ]
            then
                migrate_robot_permissions_for_project "${project}" "${harbor_name}" "${jfrog_username}" "${robot}"
            fi
        done
    done
}


migrate_project_robots()
{
    echo
    echo "================================="
    echo "Migrate Harbor Project Robot Accounts"
    echo "================================="

    identity_get_harbor_projects | while read -r project
    do
        echo
        echo "PROJECT: ${project}"

        get_harbor_project_robots "${project}" | while read -r robot
        do
            harbor_name=$(echo "${robot}" | jq -r '.name // empty')

            if [ -z "${harbor_name}" ]
            then
                echo "[SKIP] Harbor project robot without name: ${robot}"
                identity_log_skipped "project robot without name project=${project}"
                continue
            fi

            jfrog_username=$(robot_jfrog_username "${harbor_name}")
            email="$(normalize_username "${jfrog_username}")@harbor-robot.local"
            groups_json=$(jq -n --arg group "${ROBOT_GROUP}" '[$group]')

            create_jfrog_user "project-robot" "${project}/${harbor_name}" "${jfrog_username}" "${email}" "${DEFAULT_PASSWORD}" "false" "true" "${groups_json}"
            if [ "${LAST_CREATE_STATUS}" = "failed" ]
            then
                echo "[SKIP] user create/check failed, skip permissions: ${jfrog_username}"
                identity_log_skipped "skip permissions because user create/check failed: ${jfrog_username}"
                continue
            fi

            migrate_robot_permissions_for_project "${project}" "${harbor_name}" "${jfrog_username}" "${robot}"
        done
    done
}


# Harbor project members are paginated; groups are handled separately from direct users.
get_harbor_project_members()
{
    local project=$1 selected_user=${2:-} encoded_project page=1 data count filter=""
    encoded_project=$(urlencode "${project}")
    if [ -n "${selected_user}" ]; then
        filter="&entityname=$(urlencode "${selected_user}")"
    fi
    while true; do
        data=$(harbor_get_page "${HARBOR_URL}/api/v2.0/projects/${encoded_project}/members?page=${page}&page_size=${PAGE_SIZE}${filter}") || return 1
        if ! echo "${data}" | jq -e 'type == "array"' >/dev/null; then
            echo "ERROR: invalid project members response: ${project}" >&2
            return 1
        fi
        count=$(echo "${data}" | jq length)
        echo "${data}" | jq -c '.[]'
        [ "${count}" -lt "${PAGE_SIZE}" ] && break
        page=$((page+1))
    done
}

member_permissions()
{
    case "$1" in
        1) echo '["read","annotate","write","delete","managedXrayMeta","manage"]' ;;
        2) echo '["read","annotate","write"]' ;;
        3|5) echo '["read"]' ;;
        4) echo '["read","annotate","write","delete"]' ;;
        *) return 1 ;;
    esac
}

public_permission_log()
{
    printf '[PUBLIC-PERMISSION] %s\n' "$*" >&2
}

# GET and merge the full target before PUT: PUT replaces the complete target.
sync_project_user_permission()
{
    local project=$1 username=$2 permissions=$3 name encoded_name encoded_repo original payload
    name=${4:-"${project}-permission"}
    if [ "${#name}" -gt 64 ]; then
        identity_log_failed "permission name exceeds 64 characters: ${name}"
        echo "ERROR: permission name exceeds 64 characters: ${name}" >&2
        return 1
    fi
    encoded_name=$(urlencode "${name}")
    encoded_repo=$(urlencode "${project}")
    if [ "${DRY_RUN}" != "true" ]; then
        art_request GET "/artifactory/api/repositories/${encoded_repo}"
        if [ "${name}" = cit-public-anon-read ]; then
            public_permission_log "project=${project} method=GET path=/artifactory/api/repositories/${encoded_repo} http=${HTTP_CODE:-unknown}"
        fi
        if [ "${HTTP_CODE}" != 200 ]; then
            identity_log_failed "repository check project=${project} http=${HTTP_CODE}"
            echo "ERROR: repository ${project} is unavailable (HTTP ${HTTP_CODE})" >&2
            return 1
        fi
    fi
    art_request GET "/artifactory/api/v2/security/permissions/${encoded_name}"
    if [ "${name}" = cit-public-anon-read ]; then
        public_permission_log "project=${project} method=GET path=/artifactory/api/v2/security/permissions/${encoded_name} http=${HTTP_CODE:-unknown}"
    fi
    case "${HTTP_CODE}" in
        200)
            original=${HTTP_BODY}
            if ! echo "${original}" | jq -e --arg name "${name}" 'type == "object" and .name == $name and ((.repo == null) or ((.repo | type) == "object")) and ((.repo.actions == null) or ((.repo.actions | type) == "object")) and ((.repo.repositories == null) or ((.repo.repositories | type) == "array")) and ((.repo.actions.users == null) or ((.repo.actions.users | type) == "object")) and ((.repo.actions.groups == null) or ((.repo.actions.groups | type) == "object"))' >/dev/null; then
                echo "ERROR: invalid permission target response: ${name}" >&2
                identity_log_failed "invalid permission target response ${name}"
                return 1
            fi ;;
        404) original=$(jq -n --arg name "${name}" '{name:$name,repo:{repositories:[],"include-patterns":["**"],"exclude-patterns":[],actions:{users:{},groups:{}}}}') ;;
        *) echo "ERROR: check permission ${name} failed: HTTP ${HTTP_CODE}" >&2
           identity_log_failed "check permission ${name} http=${HTTP_CODE}"; return 1 ;;
    esac
    payload=$(echo "${original}" | jq -c --arg name "${name}" --arg repo "${project}" --arg user "${username}" --argjson permissions "${permissions}" \
        --arg merge "${5:-false}" '
        .name = $name | .repo = (.repo // {}) |
        .repo.repositories = ((.repo.repositories // []) + [$repo] | unique) |
        .repo["include-patterns"] = (.repo["include-patterns"] // ["**"]) |
        .repo["exclude-patterns"] = (.repo["exclude-patterns"] // []) |
        .repo.actions = (.repo.actions // {}) |
        .repo.actions.users = (.repo.actions.users // {}) |
        .repo.actions.groups = (.repo.actions.groups // {}) |
        .repo.actions.users[$user] = (
            if $merge == "true" then ((.repo.actions.users[$user] // []) + $permissions | unique)
            else $permissions end)') || return 1
    if [ "${HTTP_CODE}" = 200 ] && [ "$(echo "${original}" | jq -S -c .)" = "$(echo "${payload}" | jq -S -c .)" ]; then
        echo "[SKIP] permission already correct: ${name}/${username}"
        identity_log_skipped "permission already correct ${name} user=${username}"
        return 0
    fi
    echo "[PERMISSION] ${name}: ${project} -> ${username} ${permissions}"
    art_request PUT "/artifactory/api/v2/security/permissions/${encoded_name}" "${payload}"
    if [ "${name}" = cit-public-anon-read ]; then
        public_permission_log "project=${project} method=PUT path=/artifactory/api/v2/security/permissions/${encoded_name} http=${HTTP_CODE:-unknown}"
    fi
    case "${HTTP_CODE}" in
        200|201) identity_log_success "permission ${name} user=${username}" ;;
        *) echo "ERROR: update permission ${name} failed: HTTP ${HTTP_CODE} ${HTTP_BODY}" >&2
           identity_log_failed "permission ${name} user=${username} http=${HTTP_CODE}"; return 1 ;;
    esac
}

sync_public_access_permission()
{
    local project=$1 name=cit-public-anon-read
    local path=/access/api/v2/permissions original payload

    if [ "${DRY_RUN}" = true ]; then
        echo "[DRY-RUN] Synchronize ${name} for ${project} via ${path}"
        return 0
    fi

    access_request GET "${path}/${name}"
    public_permission_log "project=${project} phase=lookup method=GET path=${path}/${name} http=${HTTP_CODE:-unknown}"
    case "${HTTP_CODE}" in
        200)
            original=$(jq -ec --arg name "${name}" '
                select(.name == $name and (.resources | type == "object")) |
                .resources.artifact // {}
            ' <<< "${HTTP_BODY}") || {
                echo "ERROR: invalid Access permission response for ${name}" >&2
                return 1
            }
            ;;
        404) original='{}' ;;
        *)
            echo "ERROR: GET ${path}/${name}: HTTP ${HTTP_CODE} ${HTTP_BODY}" >&2
            return 1
            ;;
    esac

    payload=$(jq -c --arg repo "${project}" '
        .targets[$repo] //= {include_patterns:["**"],exclude_patterns:[]} |
        .actions.users.anonymous |= ((. // []) + ["READ"] | unique)
    ' <<< "${original}") || return 1

    if [ "${HTTP_CODE}" = 404 ]; then
        payload=$(jq -cn --arg name "${name}" --argjson artifact "${payload}" '
            {name:$name,resources:{artifact:$artifact}}
        ') || return 1
        access_request POST "${path}" "${payload}"
        public_permission_log "project=${project} phase=create method=POST path=${path} http=${HTTP_CODE:-unknown}"
    elif [ "${payload}" != "${original}" ]; then
        access_request PATCH "${path}/${name}/artifact" "${payload}"
        public_permission_log "project=${project} phase=update method=PATCH path=${path}/${name}/artifact http=${HTTP_CODE:-unknown}"
    else
        public_permission_log "project=${project} permission=${name} write=skipped reason=already-configured"
    fi

    if [[ "${HTTP_CODE}" != 2[0-9][0-9] ]]; then
        echo "ERROR: write ${name} for ${project}: HTTP ${HTTP_CODE} ${HTTP_BODY}" >&2
        return 1
    fi

    access_request GET "${path}/${name}"
    public_permission_log "project=${project} phase=readback method=GET path=${path}/${name} http=${HTTP_CODE:-unknown}"
    if [ "${HTTP_CODE}" != 200 ] || ! jq -e --arg repo "${project}" '
        .resources.artifact |
        (.targets | has($repo)) and ((.actions.users.anonymous // []) | index("READ") != null)
    ' <<< "${HTTP_BODY}" >/dev/null; then
        echo "ERROR: could not verify ${project} and anonymous READ in ${name} (HTTP ${HTTP_CODE})" >&2
        return 1
    fi
    echo "[PERMISSION] ${name}: verified ${project} -> anonymous READ"
}

sync_public_project_permission()
{
    local project=$1 encoded_project details visibility
    encoded_project=$(urlencode "${project}") || return 1
    public_permission_log "project=${project} phase=visibility method=GET path=/api/v2.0/projects/${encoded_project} dry_run=${DRY_RUN}"
    details=$(harbor_get_page "${HARBOR_URL}/api/v2.0/projects/${encoded_project}") || return 1
    if ! visibility=$(jq -er '
        .metadata.public | tostring |
        select(. == "true" or . == "false")
    ' <<< "${details}"); then
        echo "ERROR: cannot determine Harbor project visibility: ${project}" >&2
        return 1
    fi
    public_permission_log "project=${project} harbor_public=${visibility}"
    if [ "${visibility}" != true ]; then
        echo "[PERMISSION] ${project}: private, skipping anonymous access"
        return 0
    fi
    if [ -n "${ART_ACCESS_TOKEN}" ]; then
        public_permission_log "project=${project} permission=cit-public-anon-read api=access-v2"
        if [ "${DRY_RUN}" != true ]; then
            art_request GET "/artifactory/api/repositories/${encoded_project}"
            public_permission_log "project=${project} phase=repository method=GET path=/artifactory/api/repositories/${encoded_project} http=${HTTP_CODE:-unknown}"
            if [ "${HTTP_CODE}" != 200 ]; then
                echo "ERROR: repository ${project} is unavailable (HTTP ${HTTP_CODE})" >&2
                return 1
            fi
        fi
        sync_public_access_permission "${project}"
    else
        public_permission_log "project=${project} permission=cit-public-anon-read api=artifactory-v2 reason=access-token-unset"
        sync_project_user_permission "${project}" anonymous '["read"]' cit-public-anon-read true
    fi
}

migrate_project_members()
{
    local project=$1 selected_user=${2:-} members member username role permissions user
    local users_file=$3 skip_existing=${4:-false}
    if ! members=$(get_harbor_project_members "${project}" "${selected_user}"); then
        identity_log_failed "read project members project=${project}"
        return 1
    fi
    while IFS= read -r member; do
        [ -n "${member}" ] || continue
        # Member entities use entity_type=u for users and g for groups.
        if ! echo "${member}" | jq -e '(.entity_type // "") == "u" or (.member_user != null)' >/dev/null; then
            identity_log_skipped "project group or unsupported member project=${project}"
            continue
        fi
        username=$(echo "${member}" | jq -r '.entity_name // .member_user.username // empty')
        [ -n "${username}" ] || { identity_log_failed "member without username project=${project}"; continue; }
        [ -z "${selected_user}" ] || [ "${username}" = "${selected_user}" ] || continue
        user=$(jq -c --arg username "${username}" 'select(.username == $username)' "${users_file}" | head -n 1)
        if [ -z "${user}" ]; then
            identity_log_failed "Harbor user not found project=${project} user=${username}"
            continue
        fi
        if [ -n "${selected_user}" ]; then
            LAST_CREATE_STATUS=${SELECTED_USER_STATUS:-failed}
        else
            migrate_one_user "${user}"
        fi
        if [ "${LAST_CREATE_STATUS}" = failed ]; then
            identity_log_failed "skip permission project=${project} user=${username}: user check/create failed"
            continue
        fi
        if [ "${skip_existing}" = true ] && [ "${LAST_CREATE_STATUS}" = skipped ]; then
            echo "[SKIP] existing user permissions unchanged: ${project}/${username} (use --noskip to synchronize)"
            continue
        fi
        role=$(echo "${member}" | jq -r '.role_id // empty')
        if ! permissions=$(member_permissions "${role}"); then
            echo "ERROR: unsupported Harbor role ${role} for ${project}/${username}" >&2
            identity_log_failed "unsupported role project=${project} user=${username} role=${role}"
            continue
        fi
        sync_project_user_permission "${project}" "${username}" "${permissions}" || true
    done <<< "${members}"
}

migrate_one_user()
{
    local user=$1 username email sysadmin
    username=$(echo "${user}" | jq -r '.username // empty')
    email=$(echo "${user}" | jq -r '.email // empty')
    sysadmin=$(echo "${user}" | jq -r 'if (.sysadmin // false) then "true" else "false" end')
    if [ -z "${username}" ]; then
        identity_log_skipped "harbor user without username"
        LAST_CREATE_STATUS=failed
        return
    fi
    if [ -z "${email}" ] || ! valid_email "${email}"; then
        email=$(fallback_email "${username}")
    fi
    create_jfrog_user "user" "${username}" "${username}" "${email}" "${DEFAULT_PASSWORD}" "${sysadmin}" "false" "[]"
}

migrate_member_permissions()
{
    local mode=$1 selection=${2:-} skip_existing=${3:-false} users_file projects_file project selected
    local started=$SECONDS phase_started project_started project_total project_index=0
    identity_perf "migration start mode=${mode} selection=${selection:-all}"
    users_file=$(mktemp)
    projects_file=$(mktemp)
    phase_started=$SECONDS
    if [ "${mode}" = user ]; then
        identity_perf "phase start: query Harbor user username=${selection}"
        if ! get_harbor_user_by_name "${selection}" > "${users_file}"; then
            identity_log_failed "read Harbor user ${selection}"
            rm -f "${users_file}" "${projects_file}"
            return 1
        fi
    else
        identity_perf "phase start: list Harbor users"
        if ! get_harbor_users > "${users_file}"; then
            identity_log_failed "read Harbor users"
            rm -f "${users_file}" "${projects_file}"
            return 1
        fi
    fi
    identity_perf "phase done: list Harbor users count=$(wc -l < "${users_file}" | tr -d ' ') duration_s=$((SECONDS-phase_started))"
    if [ "${mode}" = user ]; then
        selected=$(jq -c --arg username "${selection}" 'select(.username == $username)' "${users_file}" | head -n 1)
        if [ -z "${selected}" ]; then
            echo "ERROR: Harbor user not found: ${selection}" >&2
            identity_log_failed "Harbor user not found: ${selection}"
            rm -f "${users_file}" "${projects_file}"
            return 1
        fi
        migrate_one_user "${selected}"
        SELECTED_USER_STATUS=${LAST_CREATE_STATUS}
        if [ "${SELECTED_USER_STATUS}" = failed ]; then
            identity_log_failed "cannot migrate permissions: user check/create failed ${selection}"
            rm -f "${users_file}" "${projects_file}"
            return 1
        fi
    fi
    phase_started=$SECONDS
    identity_perf "phase start: list Harbor projects"
    if [ "${mode}" = project ]; then
        printf '%s\n' "${selection}" > "${projects_file}"
    elif ! identity_get_harbor_projects > "${projects_file}"; then
        identity_log_failed "read Harbor projects"
        rm -f "${users_file}" "${projects_file}"
        return 1
    fi
    project_total=$(wc -l < "${projects_file}" | tr -d ' ')
    identity_perf "phase done: list Harbor projects count=${project_total} duration_s=$((SECONDS-phase_started))"
    while IFS= read -r project; do
        [ -n "${project}" ] || continue
        project_index=$((project_index+1))
        project_started=$SECONDS
        identity_perf "project start index=${project_index}/${project_total} project=${project}"
        if [ "${mode}" = user ]; then
            migrate_project_members "${project}" "${selection}" "${users_file}" || true
        else
            migrate_project_members "${project}" "" "${users_file}" "${skip_existing}" || true
        fi
        identity_perf "project done index=${project_index}/${project_total} project=${project} duration_s=$((SECONDS-project_started))"
    done < "${projects_file}"
    rm -f "${users_file}" "${projects_file}"
    identity_perf "migration done mode=${mode} projects=${project_index} duration_s=$((SECONDS-started))"
}

migrate_identity()
{
    check_commands curl jq

    migrate_groups
    migrate_users
    migrate_member_permissions all
    migrate_system_robots
    migrate_project_robots
}


identity_summary()
{
    local success_count
    local failed_count
    local skipped_count
    local existing_count

    success_count=$(wc -l < "${IDENTITY_SUCCESS_LOG}" | tr -d ' ')
    failed_count=$(wc -l < "${IDENTITY_FAILED_LOG}" | tr -d ' ')
    skipped_count=$(wc -l < "${IDENTITY_SKIPPED_LOG}" | tr -d ' ')
    existing_count=$(wc -l < "${IDENTITY_EXISTING_LOG}" | tr -d ' ')

    echo
    echo "Identity Summary:"
    echo "成功: ${success_count}"
    echo "跳过: ${skipped_count}"
    echo "已存在: ${existing_count}"
    echo "失败: ${failed_count}"

    if [ "${failed_count}" -gt 0 ]
    then
        echo
        echo "FAILED IDENTITY LIST:"
        cat "${IDENTITY_FAILED_LOG}"
    fi
}


############################################
# Copy Helm Chart
############################################

copy_helm_chart()
{

local project=$1 chart=$2 version=$3

chart_file="${chart}-${version}.tgz"
tmp_dir=$(mktemp -d)
chart_path="${tmp_dir}/${chart_file}"
trap 'rm -rf "${tmp_dir}"' RETURN
src_url="${HARBOR_URL}/chartrepo/${project}/charts/${chart_file}"
dst_url="oci://${JPD_REGISTRY}/${project}"



echo
echo "HELM SOURCE:"
echo "${src_url}"

echo "HELM DEST:"
echo "${dst_url}"


helm_push_args=()
if [ "${JPD_TLS_VERIFY}" = "false" ]
then
    helm_push_args+=(--plain-http)
fi


if curl -fsk \
-u "${HARBOR_USER}:${HARBOR_PASS}" \
-o "${chart_path}" \
"${src_url}" \
&& helm push "${chart_path}" "${dst_url}" "${helm_push_args[@]}"

then


echo "$(date '+%F %T') SUCCESS ${src_url}" \
>> "${HELM_SUCCESS_LOG}"



else


echo "$(date '+%F %T') FAILED ${src_url}" \
>> "${HELM_FAILED_LOG}"
return 1

fi

}


############################################
# Helm OCI Registry Login
############################################

helm_registry_login()
{

echo "[LOGIN] Helm OCI registry ${JPD_REGISTRY}"

if [ "${JPD_TLS_VERIFY}" = "false" ]
then
    if printf '%s' "${ART_PASS}" \
    | helm registry login "${JPD_REGISTRY}" \
      --username "${ART_USER}" \
      --password-stdin \
      --plain-http
    then
        return
    fi

    printf '%s' "${ART_PASS}" \
    | helm registry login "${JPD_REGISTRY}" \
      --username "${ART_USER}" \
      --password-stdin \
      --insecure
else
    printf '%s' "${ART_PASS}" \
    | helm registry login "${JPD_REGISTRY}" \
      --username "${ART_USER}" \
      --password-stdin
fi

}



############################################
# Copy Image
############################################

copy_image()
{

src=$1
dst=$2



echo
echo "SOURCE:"
echo "${src}"

echo "DEST:"
echo "${dst}"



if skopeo copy \
--retry-times 3 \
--src-creds "${HARBOR_USER}:${HARBOR_PASS}" \
--dest-creds "${ART_USER}:${ART_PASS}" \
--src-tls-verify="${HARBOR_TLS_VERIFY}" \
--dest-tls-verify="${JPD_TLS_VERIFY}" \
"${src}" \
"${dst}"

then


echo "$(date '+%F %T') SUCCESS ${src}" \
>> "${SUCCESS_LOG}"



else


echo "$(date '+%F %T') FAILED ${src}" \
>> "${FAILED_LOG}"
return 1

fi

}



############################################
# Main
############################################


parse_projects()
{
input=$1

echo "${input}" \
| tr ',' '\n' \
| sed 's/^[[:space:]]*//;s/[[:space:]]*$//' \
| sed '/^$/d'
}


############################################
# Select Projects
############################################

migrate_images_and_helm()
{
local project_arg=$1 repositories project_failed migration_failed=0

check_commands curl jq skopeo helm

projects=$(parse_projects "${project_arg}")


if [ -z "${projects}" ]
then

    echo "请输入需要迁移的 harbor project 名称"
    exit 1

fi


echo "${projects}" | while read -r project
do

    check_project "${project}"

done


helm_registry_login



############################################
# Migration Loop
############################################


while IFS= read -r project
do


echo
echo "================================="
echo "PROJECT: ${project}"
echo "================================="



project_failed=0
if ! create_art_repo "${project}" || ! repositories=$(get_repositories "${project}"); then
    echo "ERROR: migration setup failed: ${project}" >&2
    migration_failed=1
    continue
fi

while IFS= read -r repo
do


echo
echo "Repository:"
echo "${repo}"



[ -n "${repo}" ] || continue
if ! tags=$(get_tags "${project}" "${repo}"); then
    project_failed=1
    continue
fi



if [ -z "${tags}" ]
then

    echo "NO TAG FOUND: ${repo}"

    continue

fi



while IFS= read -r tag
do



SRC="docker://${HARBOR_REGISTRY}/${repo}:${tag}"



IMAGE_PATH=${repo#*/}



DST="docker://${JPD_REGISTRY}/${project}/${IMAGE_PATH}:${tag}"



copy_image "${SRC}" "${DST}" || project_failed=1

done <<< "${tags}"

done <<< "${repositories}"


if ! helm_charts=$(get_helm_charts "${project}"); then
    project_failed=1
fi


if [ -z "${helm_charts}" ]
then

    echo
    echo "NO HELM CHART FOUND: ${project}"

else

    while IFS= read -r chart
    do

        echo
        echo "Helm Chart:"
        echo "${chart}"

        if ! versions=$(get_helm_chart_versions "${project}" "${chart}"); then
            project_failed=1
            continue
        fi

        if [ -z "${versions}" ]
        then

            echo "NO HELM CHART VERSION FOUND: ${chart}"

            continue

        fi

        while IFS= read -r version
        do

            copy_helm_chart "${project}" "${chart}" "${version}" || project_failed=1

        done <<< "${versions}"

    done <<< "${helm_charts}"

fi

if [ "${project_failed}" -ne 0 ]; then
    public_permission_log "project=${project} sync=skipped reason=migration-incomplete"
    echo "ERROR: migration incomplete: ${project}" >&2
    migration_failed=1
else
    public_permission_log "project=${project} migration=complete sync=starting"
    if ! sync_public_project_permission "${project}"; then
        echo "ERROR: public permission synchronization failed: ${project}" >&2
        migration_failed=1
    fi
fi

done <<< "${projects}"



############################################
# Summary
############################################


echo
echo "================================="
echo "Migration Finished"
echo "================================="


success_count=$(wc -l < "${SUCCESS_LOG}" | tr -d ' ')
failed_count=$(wc -l < "${FAILED_LOG}" | tr -d ' ')
helm_success_count=$(wc -l < "${HELM_SUCCESS_LOG}" | tr -d ' ')
helm_failed_count=$(wc -l < "${HELM_FAILED_LOG}" | tr -d ' ')
total_success_count=$((success_count + helm_success_count))
total_failed_count=$((failed_count + helm_failed_count))


if [ "${success_count}" -gt 0 ]
then
    echo
    echo "SUCCESS IMAGE LIST:"
    cat "${SUCCESS_LOG}"
fi


if [ "${failed_count}" -gt 0 ]
then
    echo
    echo "FAILED IMAGE LIST:"
    cat "${FAILED_LOG}"
fi


if [ "${helm_success_count}" -gt 0 ]
then
    echo
    echo "SUCCESS HELM CHART LIST:"
    cat "${HELM_SUCCESS_LOG}"
fi


if [ "${helm_failed_count}" -gt 0 ]
then
    echo
    echo "FAILED HELM CHART LIST:"
    cat "${HELM_FAILED_LOG}"
fi


echo
echo "Summary:"
echo "镜像成功: ${success_count}"
echo "镜像失败: ${failed_count}"
echo "Helm 成功: ${helm_success_count}"
echo "Helm 失败: ${helm_failed_count}"
echo "总成功: ${total_success_count}"
echo "总失败: ${total_failed_count}"
return "${migration_failed}"
}


case "${COMMAND}" in
    mi)
        public_permission_log "command=mi script=${SCRIPT_DIR}/${0##*/} dry_run=${DRY_RUN}"
        if [ "${1:-}" = --permissions-only ]; then
            shift
            check_commands curl jq
            projects=$(parse_projects "$*")
            if [ -z "${projects}" ]; then
                usage
                exit 1
            fi
            permission_failed=0
            while IFS= read -r project; do
                sync_public_project_permission "${project}" || permission_failed=1
            done <<< "${projects}"
            exit "${permission_failed}"
        fi
        project_arg="$*"
        if [ -z "${project_arg}" ]
        then
            echo "请输入需要迁移的 harbor project 名称"
            usage
            exit 1
        fi
        migrate_images_and_helm "${project_arg}"
        ;;
    ms)
        check_commands curl jq
        if [ $# -eq 0 ]; then
            migrate_identity
        elif [ $# -eq 2 ] && [ "$1" = user ] && [ -n "$2" ] && [[ "$2" != --* ]]; then
            migrate_member_permissions user "$2" || true
        elif [ "$1" = project ]; then
            shift
            project_name=""
            project_noskip=false
            for arg in "$@"; do
                if [ "${arg}" = --noskip ] && [ "${project_noskip}" = false ]; then
                    project_noskip=true
                elif [ -z "${project_name}" ] && [[ "${arg}" != --* ]] && [ -n "${arg}" ]; then
                    project_name=${arg}
                else
                    usage
                    exit 1
                fi
            done
            if [ -z "${project_name}" ]; then
                echo "ERROR: 请指定 Harbor project 名称" >&2
                usage
                exit 1
            fi
            if [ "${project_noskip}" = true ]; then
                migrate_member_permissions project "${project_name}" false || true
            else
                migrate_member_permissions project "${project_name}" true || true
            fi
        else
            usage
            exit 1
        fi
        identity_summary
        if [ -s "${IDENTITY_FAILED_LOG}" ]; then exit 1; fi
        ;;
    *)
        usage
        exit 1
        ;;
esac
