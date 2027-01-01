#!/usr/bin/env bash
set -uo pipefail

for cmd in curl jq mktemp; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "Error: '$cmd' is not installed (sudo apt install $cmd)" >&2; exit 1; }
done

BODY_FILE=$(mktemp) || exit 1
trap 'rm -f "$BODY_FILE"' EXIT
trap 'echo; exit 130' INT TERM

RESP="" HTTP="" BASE="" TOKEN="" SERVER_NAME="" ME=""
MAS_BASE="" MAS_ID="" MAS_SECRET="" MAS_TOKEN="" MAS_EXPIRES=0 PASSWORD_LOGIN=false
U="" EU="" UID_MAS="" ITEMS=""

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

http() {
    local base=$1 bearer=$2 method=$3 path=$4 data=${5-}
    local args=(-sS -g --connect-timeout 10 --max-time 900 -X "$method" -o "$BODY_FILE" -w '%{http_code}')
    : >"$BODY_FILE"
    if [[ -n $data ]]; then
        args+=(-H 'Content-Type: application/json' --data-binary @-)
    fi
    HTTP=$(printf '%s' "$data" | curl "${args[@]}" \
        -K <(printf 'header = "Authorization: Bearer %s"\n' "$bearer") \
        "${base}${path}") || { HTTP=000; RESP=""; return 1; }
    RESP=$(<"$BODY_FILE")
    [[ $HTTP == 204 ]] && return 0
    [[ $HTTP == 2* ]] && jq -e . >/dev/null 2>&1 <<<"$RESP"
}

show_error() {
    local msg
    msg=$(jq -r 'if .errors then [.errors[].title] | join("; ")
                 else "\(.errcode // .error // "?"): \(.error_description // .error // "unknown error")" end' \
        2>/dev/null <<<"$RESP")
    echo "Request failed (HTTP $HTTP) ${msg:-empty or non-JSON response}" >&2
    if [[ $HTTP == 404 && ( -z $msg || $msg == M_UNRECOGNIZED* ) ]]; then
        echo "The admin endpoint is not reachable. Use the local port (not the public domain)," >&2
        echo "and make sure 'adminapi' is enabled in the MAS listener." >&2
    fi
}

api() {
    http "$BASE" "$TOKEN" "$1" "/_synapse/admin$2" "${3-}" || { show_error; return 1; }
}

mas_login() {
    : >"$BODY_FILE"
    HTTP=$(curl -sS --connect-timeout 10 --max-time 60 -o "$BODY_FILE" -w '%{http_code}' \
        -K <(printf 'user = "%s:%s"\n' "$MAS_ID" "$MAS_SECRET") \
        -d 'grant_type=client_credentials&scope=urn:mas:admin' \
        "${MAS_BASE}/oauth2/token") || { HTTP=000; RESP=""; show_error; return 1; }
    RESP=$(<"$BODY_FILE")
    MAS_TOKEN=$(jq -r '.access_token // empty' <<<"$RESP" 2>/dev/null)
    [[ $HTTP == 200 && -n $MAS_TOKEN ]] || { show_error; return 1; }
    MAS_EXPIRES=$((SECONDS + $(jq -r '.expires_in // 300' <<<"$RESP") - 30))
    RESP=""
}

mas_try() {
    if ((SECONDS >= MAS_EXPIRES)); then mas_login || return 1; fi
    http "$MAS_BASE" "$MAS_TOKEN" "$1" "/api/admin/v1$2" "${3-}"
}
mas() {
    mas_try "$@" || { show_error; return 1; }
}

mas_collect() {
    local path=$1 page next
    ITEMS=""
    [[ $path == *\?* ]] && path+="&" || path+="?"
    path+="page[first]=100"
    while [[ -n $path ]]; do
        mas GET "$path" || return 1
        page=$(jq -c '.data // [] | .[]' <<<"$RESP")
        [[ -z $page ]] && break
        ITEMS+="${page}"$'\n'
        next=$(jq -r '.links.next // empty' <<<"$RESP")
        path=${next#/api/admin/v1}
    done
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

ask_synapse_user() {
    ask_user "${1-}" || return 1
    api GET "/v2/users/${EU}"
}

ask_mas_user() {
    local name
    ask_user "${1-}" || return 1
    name=${U#@}
    name=${name%%:*}
    mas GET "/users/by-username/$(urlencode "$name")" || return 1
    UID_MAS=$(jq -r '.data.id' <<<"$RESP")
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

need_password_login() {
    [[ $PASSWORD_LOGIN == true ]] \
        || { echo "Password login is disabled in MAS (SSO only). Change the password in your identity provider."; return 1; }
}

get_server_info() {
    echo -e "\n--- SYNAPSE ---"
    api GET /v1/server_version && show
    echo -e "\n--- MAS ---"
    mas GET /version && show
    mas GET /site-config && show
}

list_users() {
    mas_collect "/users${1-}" || return 1
    jq -r "$JQ_CLEAN"'"ID: @\(.attributes.username|c):'"$SERVER_NAME"' | Admin: \(.attributes.admin) | Locked: \(.attributes.locked_at != null) | Deactivated: \(.attributes.deactivated_at != null) | Created: \(.attributes.created_at)"' <<<"$ITEMS"
    echo "Total: $(grep -c . <<<"$ITEMS")"
}

get_user_details() {
    ask_mas_user || return 1
    echo "--- MAS ---"
    jq '.data' <<<"$RESP"
    echo "--- Synapse ---"
    api GET "/v2/users/${EU}" && show
}

create_new_user() {
    local name display payload
    echo "With SSO, accounts are normally created at first login. A manually created account"
    echo "can block that SSO login later unless on_conflict is set on the MAS provider."
    yes_no "Continue?" || return 0
    ask name "New username [without @ and domain]"
    local LC_ALL=C
    [[ $name =~ ^[a-z0-9._=/+-]+$ ]] || { echo "Invalid username. Allowed: a-z 0-9 . _ = - / +"; return 1; }
    if [[ $PASSWORD_LOGIN == true ]]; then new_password || return 1; fi
    ask display "Display name (empty = username)"
    payload=$(jq -n --arg u "$name" --arg d "${display:-$name}" '{username: $u, displayname: $d}')
    mas POST /users "$payload" || return 1
    UID_MAS=$(jq -r '.data.id' <<<"$RESP")
    U="@${name}:${SERVER_NAME}"
    echo "Created ${U}"
    if [[ $PASSWORD_LOGIN == true ]]; then
        payload=$(PW=$PW jq -n '{password: env.PW}')
        mas POST "/users/${UID_MAS}/set-password" "$payload" && echo "Password set."
    fi
    if yes_no "Make admin?"; then
        mas POST "/users/${UID_MAS}/set-admin" '{"admin": true}' && echo "Admin enabled."
    fi
}

end_all_sessions() {
    local spec kind filter verb id count=0 failed=0
    for spec in "compat-sessions user finish" "oauth2-sessions user finish" \
        "user-sessions user finish" "personal-sessions actor_user revoke"; do
        read -r kind filter verb <<<"$spec"
        mas_collect "/${kind}?filter[${filter}]=${UID_MAS}&filter[status]=active" || { failed=$((failed + 1)); continue; }
        while read -r id; do
            [[ -n $id ]] || continue
            if mas POST "/${kind}/${id}/${verb}"; then count=$((count + 1)); else failed=$((failed + 1)); fi
        done < <(jq -r '.id' <<<"$ITEMS")
    done
    echo "Sessions ended: ${count}"
    ((failed == 0)) || { echo "WARNING: ${failed} operation(s) failed; some sessions may still be active." >&2; return 1; }
}

set_admin() {
    ask_mas_user || return 1
    if [[ $1 == false ]]; then not_self || return 1; fi
    yes_no "Set admin=$1 for ${U}?" || { echo "Canceled."; return 0; }
    mas POST "/users/${UID_MAS}/set-admin" "{\"admin\": $1}" || return 1
    echo "Done: ${U} admin=$1"
    if [[ $1 == false ]]; then
        echo "Existing tokens KEEP admin access until their sessions end."
        yes_no "End all sessions of ${U} now?" && end_all_sessions
    fi
}

reset_password() {
    local payload
    need_password_login || return 1
    ask_mas_user || return 1
    jq -e '.data.attributes.deactivated_at == null' >/dev/null <<<"$RESP" \
        || { echo "Account is deactivated. Reactivate it first."; return 1; }
    new_password || return 1
    payload=$(PW=$PW jq -n '{password: env.PW}')
    mas POST "/users/${UID_MAS}/set-password" "$payload" || return 1
    echo "Password changed."
    yes_no "Also log out all sessions?" && end_all_sessions
}

manage_sessions() {
    local list sid line kind
    ask_mas_user || return 1
    list=""
    for kind in compat-sessions oauth2-sessions; do
        mas_collect "/${kind}?filter[user]=${UID_MAS}&filter[status]=active" || return 1
        [[ -n $ITEMS ]] || continue
        list+=$(jq -r --arg k "$kind" "$JQ_CLEAN"'
            .attributes as $a
            | ($a.device_id // ([($a.scope // "") | split(" ")[]
                | select(test("client:device:")) | sub("^.*client:device:"; "")][0]) // "-") as $dev
            | "\($k)\t\(.id)\tDevice: \($dev|c) | Name: \($a.human_name // $a.user_agent // "-"|c) | IP: \($a.last_active_ip // "-"|c) | Last active: \($a.last_active_at // "-")"' <<<"$ITEMS")$'\n'
    done
    [[ -n $list ]] || { echo "No active client sessions."; return 0; }
    echo -e "\n--- ACTIVE SESSIONS FOR ${U} ---"
    awk -F'\t' 'NF {print "Session: " $2 " | " $3}' <<<"$list"

    yes_no "End a specific session?" || return 0
    ask sid "Session ID to end"
    line=$(awk -F'\t' -v s="$sid" '$2 == s {print $1}' <<<"$list")
    [[ -n $sid && -n $line ]] || { echo "No such session for this user."; return 1; }
    mas POST "/${line}/${sid}/finish" && echo "Session ended; MAS will sync the device list to Synapse."
}

logout_everywhere() {
    ask_mas_user || return 1
    not_self || return 1
    yes_no "End ALL sessions of ${U}?" || { echo "Canceled."; return 0; }
    end_all_sessions
}

lock_user() {
    local choice
    ask_mas_user || return 1
    not_self || return 1
    ask choice "[l]ock, [u]nlock, or Enter to cancel"
    case $choice in
        l|L) mas POST "/users/${UID_MAS}/lock" && echo "${U} locked (sessions are kept, but unusable)." ;;
        u|U) mas POST "/users/${UID_MAS}/unlock" && echo "${U} unlocked." ;;
        *) echo "Canceled." ;;
    esac
}

reactivate_user() {
    ask_mas_user || return 1
    jq -e '.data.attributes.deactivated_at != null' >/dev/null <<<"$RESP" \
        || { echo "Account is not deactivated."; return 0; }
    yes_no "Reactivate and unlock ${U}?" || { echo "Canceled."; return 0; }
    mas POST "/users/${UID_MAS}/reactivate" || return 1
    mas POST "/users/${UID_MAS}/unlock" || return 1
    echo "Reactivated ${U}"
    if [[ $PASSWORD_LOGIN == true ]]; then echo "Use 'Reset Password' to set a new password."; fi
}

deactivate_user() {
    local skip_erase=true
    ask_mas_user || return 1
    not_self || return 1
    echo "Deactivation ends all sessions and removes the user from all rooms."
    yes_no "Also GDPR-erase (hide messages from future joiners, remove profile)?" && skip_erase=false
    confirm_exact "$U" || return 0
    mas POST "/users/${UID_MAS}/deactivate" "{\"skip_erase\": ${skip_erase}}" && { echo "Deactivated ${U}"; show; }
}

view_user_rooms() {
    ask_synapse_user || return 1
    api GET "/v1/users/${EU}/joined_rooms" && show
}

toggle_shadow_ban() {
    local choice
    ask_synapse_user || return 1
    not_self || return 1
    ask choice "Shadow ban: [e]nable, [d]isable, or Enter to cancel"
    case $choice in
        e|E) api POST "/v1/users/${EU}/shadow_ban" '{}' && echo "Shadow ban ENABLED for ${U}" ;;
        d|D) api DELETE "/v1/users/${EU}/shadow_ban" && echo "Shadow ban DISABLED for ${U}" ;;
        *) echo "Canceled." ;;
    esac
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
    ask_synapse_user "User to join" || return 1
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

check_url() {
    local url=${1%/}
    [[ $url == *://* ]] || url="https://${url}"
    if ! [[ $url =~ ^https://[^/[:space:]]+$ || $url =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?$ ]]; then
        echo "Use https://host[:port]. Plain http is allowed for localhost only." >&2
        return 1
    fi
    printf '%s' "$url"
}

connect() {
    local url=${SYNAPSE_URL-} mas_url=${MAS_URL-} safe='^[A-Za-z0-9._~+/=-]+$'
    TOKEN=${SYNAPSE_ADMIN_TOKEN-} MAS_ID=${MAS_CLIENT_ID-} MAS_SECRET=${MAS_CLIENT_SECRET-}

    [[ -n $url ]] || ask url "Synapse URL [Enter = http://127.0.0.1:9518]"
    [[ -n $mas_url ]] || ask mas_url "MAS URL [Enter = http://127.0.0.1:9525]"
    BASE=$(check_url "${url:-http://127.0.0.1:9518}") || return 1
    MAS_BASE=$(check_url "${mas_url:-http://127.0.0.1:9525}") || return 1

    [[ -n $TOKEN ]] || ask_secret TOKEN "Synapse admin access token"
    [[ -n $MAS_ID ]] || ask MAS_ID "MAS admin client ID"
    [[ -n $MAS_SECRET ]] || ask_secret MAS_SECRET "MAS admin client secret"
    [[ $TOKEN =~ $safe && $MAS_ID =~ $safe && $MAS_SECRET =~ $safe ]] \
        || { echo "A token, ID or secret is empty or has invalid characters." >&2; return 1; }

    http "$BASE" "$TOKEN" GET /_matrix/client/v3/account/whoami || { show_error; return 1; }
    ME=$(jq -r '.user_id // empty' <<<"$RESP")
    [[ $ME == @*:* ]] || { echo "Unexpected whoami response." >&2; return 1; }
    SERVER_NAME=${ME#*:}

    api GET /v1/server_version || { echo "Cannot use the Synapse Admin API with this token or URL." >&2; return 1; }
    local version
    version=$(jq -r '.server_version' <<<"$RESP")

    mas_login || { echo "Cannot get a MAS admin token. Check the client and policy.data.admin_clients." >&2; return 1; }
    mas GET /site-config || return 1
    PASSWORD_LOGIN=$(jq -r '.password_login_enabled' <<<"$RESP")
    echo "Connected as ${ME} (Synapse ${version}, password login: ${PASSWORD_LOGIN})"
}

menu() {
    cat <<'MENU'

==========================================
 SYNAPSE + MAS ADMIN MENU
==========================================
 [ SERVER ]
  1. Server Information & Version
 [ USERS - MAS ]
  2. View All Users
  3. View Admins Only
  4. View User Details
  5. Create New User
  6. Promote User to Admin
  7. Demote User from Admin
  8. Reset Password (if password login is on)
  9. Manage Client Sessions
 10. Force Logout (all sessions)
 11. Lock / Unlock Account
 12. Reactivate Account
 13. Deactivate Account
 [ USERS - SYNAPSE ]
 14. View Joined Rooms by User
 15. Shadow Ban (Enable/Disable)
 [ ROOMS ]
 16. View All Server Rooms
 17. View Room Details
 18. Force Join / Room Admin
 19. Purge / Delete Room
 [ MEDIA ]
 20. Purge Remote Media Cache
  0. Exit
==========================================
MENU
}

main() {
    local choice
    echo "=== SYNAPSE + MAS ADMIN TOOLKIT ==="
    connect || exit 1
    while :; do
        menu
        ask choice "Select an option [0-20]"
        case $choice in
            1) get_server_info ;;
            2) list_users ;;
            3) list_users '?filter[admin]=true' ;;
            4) get_user_details ;;
            5) create_new_user ;;
            6) set_admin true ;;
            7) set_admin false ;;
            8) reset_password ;;
            9) manage_sessions ;;
            10) logout_everywhere ;;
            11) lock_user ;;
            12) reactivate_user ;;
            13) deactivate_user ;;
            14) view_user_rooms ;;
            15) toggle_shadow_ban ;;
            16) list_all_rooms ;;
            17) get_room_details ;;
            18) join_room_takeover ;;
            19) delete_room ;;
            20) purge_remote_media ;;
            0) echo "Done."; exit 0 ;;
            *) echo "Invalid choice!" ;;
        esac
    done
}

main "$@"