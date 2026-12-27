#!/usr/bin/env bash
set -uo pipefail

for cmd in curl jq mktemp; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Error: '$cmd' is not installed (sudo apt install $cmd)" >&2; exit 1; }
done

BODY_FILE=$(mktemp) || exit 1
trap 'rm -f "$BODY_FILE"' EXIT
trap 'echo; exit 130' INT TERM

RESP="" HTTP="" BASE="" TOKEN="" SERVER_NAME="" ME=""

ask() {
    IFS= read -rp "$2: " "$1" || { echo; exit 0; }
}
ask_secret() {
    IFS= read -rsp "$2: " "$1" || { echo; exit 0; }
    echo
}
yes_no() {
    local a
    ask a "$1 (y/N)"
    [[ $a =~ ^[Yy]$ ]]
}
confirm_exact() {
    local a
    ask a "Type '$1' to confirm"
    [[ $a == "$1" ]] || { echo "Canceled."; return 1; }
}

urlencode() { jq -rn --arg x "$1" '$x|@uri'; }

request() {
    local method=$1 path=$2 data=${3-}
    local args=(-sS --connect-timeout 10 --max-time 900 -X "$method" -o "$BODY_FILE" -w '%{http_code}')
    : >"$BODY_FILE"
    if [[ -n $data ]]; then
        args+=(-H 'Content-Type: application/json' --data-binary @-)
    fi
    HTTP=$(printf '%s' "$data" | curl "${args[@]}" \
        -K <(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN") \
        "${BASE}${path}") || { HTTP=000; RESP=""; return 1; }
    RESP=$(<"$BODY_FILE")
    [[ $HTTP == 2* ]] && jq -e . >/dev/null 2>&1 <<<"$RESP"
}

show_error() {
    local msg
    msg=$(jq -r '"\(.errcode // "?"): \(.error // "unknown error")"' 2>/dev/null <<<"$RESP") || msg="non-JSON response"
    echo "Request failed (HTTP $HTTP) ${msg:-empty response}" >&2
    if [[ $HTTP == 404 && ( -z $msg || $msg == "non-JSON response" || $msg == M_UNRECOGNIZED* ) ]]; then
        echo "The reverse proxy is probably not forwarding /_synapse/admin (recommended for security)." >&2
        echo "Run this on the Synapse host with http://127.0.0.1:8008 (or your listener port), or use an SSH tunnel." >&2
    fi
}

api() {
    request "$1" "/_synapse/admin$2" "${3-}" || { show_error; return 1; }
}

show() { jq . <<<"$RESP"; }

JQ_CLEAN='def c: tostring | gsub("[\u0000-\u001f\u007f-\u009f]"; " ");'

ask_user() {
    ask U "${1:-User ID} [@user:${SERVER_NAME} or just username]"
    [[ -n $U ]] || { echo "Canceled."; return 1; }
    [[ $U == @* ]] || U="@${U}"
    [[ $U == *:* ]] || U="${U}:${SERVER_NAME}"
    if [[ ${U#*:} != "$SERVER_NAME" ]]; then
        echo "Only local users (*:${SERVER_NAME}) can be managed."
        return 1
    fi
    EU=$(urlencode "$U")
}

ask_existing_user() {
    ask_user "${1-}" || return 1
    api GET "/v2/users/${EU}"
}

not_self() {
    [[ $U != "$ME" ]] || { echo "Refusing: that is the account you are logged in with."; return 1; }
}

ask_room() {
    ask R "Room ID [!id:server]"
    [[ $R == !* ]] || { echo "A room ID must start with '!'."; return 1; }
    ER=$(urlencode "$R")
}

new_password() {
    local again
    ask_secret PW "New password"
    ask_secret again "Repeat password"
    [[ -n $PW ]] || { echo "Password cannot be empty."; return 1; }
    [[ $PW == "$again" ]] || { echo "Passwords do not match."; return 1; }
}

get_server_info() {
    echo -e "\n--- SERVER INFORMATION ---"
    api GET /v1/server_version && show
}

list_users() {
    local from="" total=0 n
    while :; do
        api GET "/v2/users?limit=500&deactivated=true&locked=true${1-}${from:+&from=$(urlencode "$from")}" || return 1
        jq -r "$JQ_CLEAN"'.users[] | "ID: \(.name|c) | Name: \(.displayname // "-"|c) | Admin: \(.admin == true or .admin == 1) | Deactivated: \(.deactivated == true or .deactivated == 1) | Locked: \(.locked // false) | ShadowBanned: \(.shadow_banned == true or .shadow_banned == 1)"' <<<"$RESP"
        n=$(jq '.users|length' <<<"$RESP")
        total=$((total + n))
        from=$(jq -r '.next_token // empty' <<<"$RESP")
        [[ -n $from ]] || break
    done
    echo "Total: $total"
}

get_user_details() {
    ask_existing_user && show
}

create_new_user() {
    local name display admin=false payload
    ask name "New username [without @ and domain]"
    local LC_ALL=C
    [[ $name =~ ^[a-z0-9._=/+-]+$ ]] || { echo "Invalid username. Allowed: a-z 0-9 . _ = - / +"; return 1; }
    U="@${name}:${SERVER_NAME}"
    EU=$(urlencode "$U")

    if request GET "/_synapse/admin/v2/users/${EU}"; then
        echo "User ${U} already exists. Nothing changed."
        return 1
    elif [[ $HTTP != 404 || $(jq -r '.errcode // empty' <<<"$RESP" 2>/dev/null) != M_NOT_FOUND ]]; then
        show_error
        return 1
    fi

    new_password || return 1
    ask display "Display name (empty = username)"
    yes_no "Make admin?" && admin=true
    payload=$(PW=$PW jq -n --arg n "${display:-$name}" --argjson a "$admin" \
        '{password: env.PW, displayname: $n, admin: $a}')
    api PUT "/v2/users/${EU}" "$payload" && { echo "Created ${U}"; show; }
}

set_admin() {
    ask_existing_user || return 1
    if [[ $1 == false ]]; then not_self || return 1; fi
    yes_no "Set admin=$1 for ${U}?" || { echo "Canceled."; return 0; }
    api PUT "/v1/users/${EU}/admin" "{\"admin\": $1}" && echo "Done: ${U} admin=$1"
}

reset_password() {
    local payload
    ask_existing_user || return 1
    if jq -e '.deactivated == true or .deactivated == 1' >/dev/null <<<"$RESP"; then
        echo "Account is deactivated. Use 'Reactivate Account' instead."
        return 1
    fi
    new_password || return 1
    payload=$(PW=$PW jq -n '{new_password: env.PW, logout_devices: true}')
    api POST "/v1/reset_password/${EU}" "$payload" && echo "Password changed; all sessions logged out."
}

manage_devices() {
    local dev ed
    ask_existing_user || return 1
    api GET "/v2/users/${EU}/devices" || return 1
    echo -e "\n--- DEVICES FOR ${U} ---"
    jq -r "$JQ_CLEAN"'.devices[] | "Device ID: \(.device_id|c) | Name: \(.display_name // "-"|c) | IP: \(.last_seen_ip // "-"|c) | Last seen: \(if .last_seen_ts then (.last_seen_ts/1000|floor|todate) else "-" end)"' <<<"$RESP"
    jq -e '.devices|length > 0' >/dev/null <<<"$RESP" || { echo "No devices."; return 0; }

    yes_no "Delete a specific device?" || return 0
    ask dev "Device ID to delete"
    jq -e --arg d "$dev" 'any(.devices[]; .device_id == $d)' >/dev/null <<<"$RESP" \
        || { echo "No such device for this user."; return 1; }
    ed=$(urlencode "$dev")
    api DELETE "/v2/users/${EU}/devices/${ed}" && echo "Device deleted."
}

view_user_rooms() {
    ask_existing_user || return 1
    api GET "/v1/users/${EU}/joined_rooms" && show
}

toggle_shadow_ban() {
    local choice
    ask_existing_user || return 1
    not_self || return 1
    ask choice "Shadow ban: [e]nable, [d]isable, or Enter to cancel"
    case $choice in
        e|E) api POST "/v1/users/${EU}/shadow_ban" '{}' && echo "Shadow ban ENABLED for ${U}" ;;
        d|D) api DELETE "/v1/users/${EU}/shadow_ban" && echo "Shadow ban DISABLED for ${U}" ;;
        *) echo "Canceled." ;;
    esac
}

reactivate_user() {
    local payload
    ask_existing_user || return 1
    jq -e '.deactivated == true or .deactivated == 1' >/dev/null <<<"$RESP" \
        || { echo "Account is not deactivated."; return 0; }
    if yes_no "Set a new password? (answer N only for SSO accounts)"; then
        new_password || return 1
        payload=$(PW=$PW jq -n '{deactivated: false, password: env.PW}')
    else
        payload='{"deactivated": false}'
    fi
    api PUT "/v2/users/${EU}" "$payload" && echo "Reactivated ${U}"
}

deactivate_user() {
    local erase=false
    ask_existing_user || return 1
    not_self || return 1
    echo "Deactivation removes all sessions, E2EE keys and room memberships."
    yes_no "Also GDPR-erase (hide messages from future joiners, remove profile)?" && erase=true
    confirm_exact "$U" || return 0
    api POST "/v1/deactivate/${EU}" "{\"erase\": ${erase}}" && { echo "Deactivated ${U}"; show; }
}

list_all_rooms() {
    local from="" total=0 n
    while :; do
        api GET "/v1/rooms?limit=500${from:+&from=$(urlencode "$from")}" || return 1
        jq -r "$JQ_CLEAN"'.rooms[] | "Room ID: \(.room_id|c) | Name: \(.name // .canonical_alias // "-"|c) | Members: \(.joined_members) (local \(.joined_local_members)) | Encryption: \(.encryption // "No"|c)"' <<<"$RESP"
        n=$(jq '.rooms|length' <<<"$RESP")
        total=$((total + n))
        from=$(jq -r '.next_batch // empty' <<<"$RESP")
        [[ -n $from ]] || break
    done
    echo "Total: $total"
}

get_room_details() {
    ask_room || return 1
    api GET "/v1/rooms/${ER}" && show
}

join_room_takeover() {
    local target et payload room_id
    ask target "Room ID or alias [!id:server or #alias:server]"
    [[ $target == [\!#]* ]] || { echo "Must start with '!' or '#'."; return 1; }
    ask_existing_user "User to join" || return 1
    et=$(urlencode "$target")
    payload=$(jq -n --arg u "$U" '{user_id: $u}')

    if api POST "/v1/join/${et}" "$payload"; then
        room_id=$(jq -r '.room_id' <<<"$RESP")
        echo "Joined ${U} to ${room_id}"
    else
        echo "Join failed. For invite-only rooms, try granting room admin below."
    fi

    yes_no "Grant ${U} room admin (highest local power level)?" || return 0
    api POST "/v1/rooms/${et}/make_room_admin" "$payload" && echo "Room admin granted."
}

delete_room() {
    local delete_id status i
    ask_room || return 1
    api GET "/v1/rooms/${ER}" || return 1
    jq -r "$JQ_CLEAN"'"Name: \(.name // "-"|c) | Members: \(.joined_members) | Local: \(.joined_local_members)"' <<<"$RESP"
    echo "This removes all local users, BLOCKS the room and PURGES its history. It cannot be undone."
    confirm_exact "$R" || return 0

    api DELETE "/v2/rooms/${ER}" '{"block": true, "purge": true}' || return 1
    delete_id=$(jq -r '.delete_id // empty' <<<"$RESP")
    [[ -n $delete_id ]] || { echo "No delete_id returned:"; show; return 1; }
    echo "Deletion started (delete_id: ${delete_id})"

    for ((i = 0; i < 100; i++)); do
        sleep 3
        api GET "/v2/rooms/delete_status/$(urlencode "$delete_id")" || return 1
        status=$(jq -r '.status' <<<"$RESP")
        echo "Status: $status"
        case $status in
            complete) show; return 0 ;;
            failed) show; return 1 ;;
        esac
    done
    echo "Still running on the server. Query delete_id ${delete_id} later."
}

purge_remote_media() {
    local days before_ms
    ask days "Purge remote media not accessed for how many days? [e.g. 30]"
    [[ $days =~ ^[0-9]{1,5}$ ]] && ((10#$days >= 1)) || { echo "Enter a whole number from 1 to 99999."; return 1; }
    before_ms=$((($(date +%s) - 10#$days * 86400) * 1000))
    ((before_ms > 0)) || { echo "Number of days is too large."; return 1; }
    yes_no "Purge remote media older than $((10#$days)) days?" || { echo "Canceled."; return 0; }
    api POST "/v1/purge_media_cache?before_ts=${before_ms}" '{}' && show
}

connect() {
    local url=${SYNAPSE_URL-}
    TOKEN=${SYNAPSE_ADMIN_TOKEN-}
    [[ -n $url ]] || ask url "Homeserver address [matrix.domain.com or http://localhost:8008]"
    url=${url%/}
    [[ $url == *://* ]] || url="https://${url}"
    if ! [[ $url =~ ^https://[^/[:space:]]+$ || $url =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?$ ]]; then
        echo "Use https://host[:port]. Plain http is allowed for localhost only." >&2
        return 1
    fi
    BASE=$url
    [[ -n $TOKEN ]] || ask_secret TOKEN "Admin access token"
    [[ $TOKEN =~ ^[A-Za-z0-9._~+/=-]+$ ]] || { echo "Token is empty or has invalid characters." >&2; return 1; }

    request GET /_matrix/client/v3/account/whoami || { show_error; return 1; }
    ME=$(jq -r '.user_id // empty' <<<"$RESP")
    [[ $ME == @*:* ]] || { echo "Unexpected whoami response." >&2; return 1; }
    SERVER_NAME=${ME#*:}

    api GET /v1/server_version || { echo "Cannot use the Admin API with this token or URL." >&2; return 1; }
    echo "Connected as ${ME} (Synapse $(jq -r '.server_version' <<<"$RESP"))"
}

menu() {
    cat <<'MENU'

==========================================
 SYNAPSE ADMIN API MANAGEMENT MENU
==========================================
 [ SERVER ]
  1. Server Information & Version
 [ USERS ]
  2. View All Users
  3. View Admins Only
  4. View User Details
  5. Create New User
  6. Promote User to Admin
  7. Demote User from Admin
  8. Reset Password (+ Force Logout)
  9. Manage Devices / Sessions
 10. View Joined Rooms by User
 11. Shadow Ban (Enable/Disable)
 12. Reactivate Account
 13. Deactivate Account
 [ ROOMS ]
 14. View All Server Rooms
 15. View Room Details
 16. Force Join / Room Admin
 17. Purge / Delete Room
 [ MEDIA ]
 18. Purge Remote Media Cache
  0. Exit
==========================================
MENU
}

main() {
    local choice
    echo "=== SYNAPSE ADMIN TOOLKIT ==="
    connect || exit 1
    while :; do
        menu
        ask choice "Select an option [0-18]"
        case $choice in
            1) get_server_info ;;
            2) list_users ;;
            3) list_users '&admins=true' ;;
            4) get_user_details ;;
            5) create_new_user ;;
            6) set_admin true ;;
            7) set_admin false ;;
            8) reset_password ;;
            9) manage_devices ;;
            10) view_user_rooms ;;
            11) toggle_shadow_ban ;;
            12) reactivate_user ;;
            13) deactivate_user ;;
            14) list_all_rooms ;;
            15) get_room_details ;;
            16) join_room_takeover ;;
            17) delete_room ;;
            18) purge_remote_media ;;
            0) echo "Done."; exit 0 ;;
            *) echo "Invalid choice!" ;;
        esac
    done
}

main "$@"