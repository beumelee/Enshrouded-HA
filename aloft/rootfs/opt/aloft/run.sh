#!/usr/bin/env bash
# Startet und überwacht den Aloft-Server (Aloft.exe im Servermodus) in der Home-Assistant-App.
set -uo pipefail

DATA_DIR="${DATA_DIR:-/data}"
CONFIG_DIR="${CONFIG_DIR:-/config}"

OPTIONS_FILE="${DATA_DIR}/options.json"
SERVER_DIR="${DATA_DIR}/steam_server"
SERVER_EXE="Aloft.exe"
SERVER_LOG="${SERVER_DIR}/server.log"
CREATE_LOG="${SERVER_DIR}/create.log"
ROOM_CODE_FILE="${SERVER_DIR}/ServerRoomCode.txt"
GAME_DATA_DIR="${CONFIG_DIR}/aloft_data"          # Spielstände (im HA-Backup, per Samba erreichbar)
STEAMCMD="${STEAMCMD_PATH}/steamcmd.sh"
STEAMCMD_STATE="${DATA_DIR}/steamcmd_config"       # gespeicherte Steam-Anmeldung
PROTON="${PROTON_PATH}/proton"
PFX="${STEAM_COMPAT_DATA_PATH}/pfx"
LOCALLOW="${PFX}/drive_c/users/steamuser/AppData/LocalLow/Astrolabe Interactive"
STEAM_APP_ID=1660080
CHECK_INTERVAL=15
STATUS_INTERVAL=600
STARTUP_TIMEOUT=900
CREATE_TIMEOUT=1800
MEMORY_STRIKES=3

XVFB_DISPLAY=":99"

STOP_REQUESTED=0
SERVER_PID=""
TAIL_PID=""
ROOM_CODE=""

log()   { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1: ${*:2}"; }
info()  { log INFO "$@"; }
warn()  { log WARN "$@"; }
fatal() { log ERROR "$@"; exit 1; }

as_steam() { gosu steam "$@"; }

on_signal() {
    info "Stopp angefordert"
    STOP_REQUESTED=1
}
trap on_signal TERM INT

pause() {
    sleep "$1" &
    wait $! || true
}

option() {
    jq -r --arg key "$1" '.[$key] | if . == null then "" else tostring end' "$OPTIONS_FILE"
}

read_options() {
    [[ -r "$OPTIONS_FILE" ]] || fatal "${OPTIONS_FILE} nicht gefunden"
    STEAM_USERNAME=$(option steam_username)
    STEAM_PASSWORD=$(option steam_password)
    STEAM_GUARD_CODE=$(option steam_guard_code)
    SERVER_NAME=$(option server_name)
    WORLD_NAME=$(option world_name)
    ISLAND_COUNT=$(option island_count)
    CORRUPTION_COUNT=$(option corruption_count)
    CREATIVE=$(option creative)
    MAX_PLAYERS=$(option max_players)
    VISIBLE=$(option visible)
    PRIVATE_ISLANDS=$(option private_islands)
    ADMIN_STEAM_IDS=$(option admin_steam_ids)
    SERVER_PORT=$(option server_port)
    NOTIFY_FRIEND_CODE=$(option notify_friend_code)
    AUTO_UPDATE=$(option auto_update)
    MEMORY_LIMIT_GB=$(option memory_limit_gb)

    [[ -n "$STEAM_USERNAME" ]] || fatal "steam_username fehlt - Aloft lässt sich nur mit einem Steam-Konto herunterladen, das das Spiel besitzt"
    local id
    for id in $ADMIN_STEAM_IDS; do
        [[ "$id" =~ ^[0-9]{17}$ ]] || fatal "admin_steam_ids: '${id}' ist keine SteamID64 (17 Ziffern)"
    done
}

ensure_owned() {
    local dir
    for dir in "$@"; do
        mkdir -p "$dir" || fatal "Kann ${dir} nicht anlegen"
        [[ "$(stat -c %U "$dir")" == steam ]] || chown -R steam:steam "$dir"
    done
}

prepare_dirs() {
    ensure_owned "$SERVER_DIR" "$STEAM_COMPAT_DATA_PATH" "$STEAMCMD_STATE" "$GAME_DATA_DIR"
    # Per Samba hineinkopierte Spielstände gehören root -> immer korrigieren
    chown -R steam:steam "$GAME_DATA_DIR"

    # Steam-Anmeldung (Token) und Machine-ID überleben so App-Updates,
    # sonst fragt Steam nach jedem Update erneut nach Steam Guard
    if [[ -s "$DATA_DIR/machine-id" ]]; then
        cp "$DATA_DIR/machine-id" /etc/machine-id
    else
        cp /etc/machine-id "$DATA_DIR/machine-id"
    fi
    # SteamCMD legt config.vdf (Login-Token) je nach Version unter steamcmd/config
    # oder ~/Steam/config ab -> beide auf denselben dauerhaften Ordner zeigen lassen
    local cfg
    for cfg in "$STEAMCMD_PATH/config" "$HOME/Steam/config"; do
        as_steam mkdir -p "$(dirname "$cfg")"
        if [[ -d "$cfg" && ! -L "$cfg" ]]; then
            cp -an "$cfg/." "$STEAMCMD_STATE/" 2>/dev/null
            rm -rf "$cfg"
        fi
        ln -sfn "$STEAMCMD_STATE" "$cfg"
        chown -h steam:steam "$cfg"
    done
    chown -R steam:steam "$STEAMCMD_STATE"

    if ! awk -F: '/^cpu MHz/ && $2 + 0 > 0 { found = 1 } END { exit !found }' /proc/cpuinfo; then
        export CPU_MHZ=1500.000
    fi
}

# Proton-Prefix anlegen und den Aloft-Datenordner (Spielstände) nach /config umleiten
prepare_prefix() {
    if [[ ! -d "$PFX/drive_c/users/steamuser" ]]; then
        info "Lege Proton-Prefix an (einmalig) ..."
        # Proton legt den Prefix vor dem ersten Programmstart an
        (cd "$SERVER_DIR" && as_steam "$PROTON" run wineboot.exe -u) >/dev/null 2>&1
        kill_wine
    fi
    [[ -d "$PFX/drive_c/users/steamuser" ]] || fatal "Proton-Prefix konnte nicht angelegt werden"
    as_steam mkdir -p "$LOCALLOW"
    if [[ -d "$LOCALLOW/Aloft" && ! -L "$LOCALLOW/Aloft" ]]; then
        warn "Übernehme vorhandene Aloft-Daten aus dem Prefix nach ${GAME_DATA_DIR}"
        cp -an "$LOCALLOW/Aloft/." "$GAME_DATA_DIR/"
        rm -rf "$LOCALLOW/Aloft"
    fi
    as_steam ln -sfn "$GAME_DATA_DIR" "$LOCALLOW/Aloft"
}

# Unity erzeugt auch mit -batchmode ein (unsichtbares) Fenster. Unter Wine braucht das
# einen X-Server, sonst: "Failed to create batch mode window". Xvfb läuft als root,
# damit kill_wine (beendet alle steam-Prozesse) ihn nicht mitreißt.
start_xvfb() {
    export DISPLAY="$XVFB_DISPLAY"
    if pgrep -x Xvfb >/dev/null; then
        return 0
    fi
    rm -f "/tmp/.X${XVFB_DISPLAY#:}-lock" "/tmp/.X11-unix/X${XVFB_DISPLAY#:}"
    Xvfb "$XVFB_DISPLAY" -screen 0 1024x768x24 -nolisten tcp -ac >/dev/null 2>&1 &
    local i
    for i in $(seq 1 20); do
        [[ -S "/tmp/.X11-unix/X${XVFB_DISPLAY#:}" ]] && return 0
        sleep 0.5
    done
    fatal "Virtueller Bildschirm (Xvfb) startet nicht"
}

installed_build() {
    awk -F'"' '$2 == "buildid" { print $4; exit }' \
        "$SERVER_DIR/steamapps/appmanifest_${STEAM_APP_ID}.acf" 2>/dev/null
}

# Ein SteamCMD-Lauf mit den übergebenen Login-Argumenten.
# Rückgabe: 0 ok, 2 Steam Guard/Login abgelehnt, 3 falsches Passwort, 4 Spiel nicht im Besitz, 1 sonst
steamcmd_run() {
    local out rc
    out=$(mktemp)
    as_steam "$STEAMCMD" +@sSteamCmdForcePlatformType windows \
        +force_install_dir "$SERVER_DIR" "$@" \
        +app_update "$STEAM_APP_ID" validate +quit 2>&1 | tee "$out"
    rc=${PIPESTATUS[0]}
    if (( rc == 0 )) && [[ -f "$SERVER_DIR/$SERVER_EXE" ]]; then rc=0
    elif grep -qiE "Invalid Password|InvalidPassword" "$out"; then rc=3
    elif grep -qiE "No subscription|not subscribed|Missing license" "$out"; then rc=4
    elif grep -qiE "Steam Guard|Two-factor|TwoFactor|confirmation|AccountLogonDenied|Login Failure|Cached credentials not found|password" "$out"; then rc=2
    else rc=1
    fi
    rm -f "$out"
    return $rc
}

has_cached_login() {
    grep -qs "ConnectCache" "$STEAMCMD_STATE/config.vdf"
}

# Rückgabe 0 = aktuell, sonst fehlgeschlagen (Grund steht im Log)
update_server() {
    info "Lade/prüfe Aloft über SteamCMD als ${STEAM_USERNAME} ..."
    local rc
    # 1. Gespeicherte Anmeldung: kommt ohne Steam-Guard-Anfrage aus
    if has_cached_login; then
        steamcmd_run +login "$STEAM_USERNAME"; rc=$?
        if (( rc == 0 )); then
            info "Aloft-Build $(installed_build) ist installiert (gespeicherte Steam-Anmeldung)"
            return 0
        fi
        (( rc == 4 )) && { warn "Das Steam-Konto ${STEAM_USERNAME} besitzt Aloft nicht"; return 1; }
        warn "Gespeicherte Steam-Anmeldung funktioniert nicht (mehr)"
    fi
    # 2. Mit Passwort (+ ggf. E-Mail-Code); löst bei Handy-Authenticator eine Anfrage aus
    if [[ -z "$STEAM_PASSWORD" ]]; then
        warn "Kein steam_password gesetzt - für eine neue Anmeldung Passwort eintragen und neu starten"
        return 1
    fi
    local login=(+login "$STEAM_USERNAME" "$STEAM_PASSWORD")
    [[ -n "$STEAM_GUARD_CODE" ]] && login+=("$STEAM_GUARD_CODE")
    warn ">>> Steam Guard: Anmeldung JETZT in der Steam-App am Handy bestätigen (ca. 1 Minute Zeit) <<<"
    notify "Aloft: Steam-Anmeldung bestätigen" "Bitte jetzt in der Steam-App am Handy die Anmeldung bestätigen (ca. 1 Minute Zeit)."
    steamcmd_run "${login[@]}"; rc=$?
    case $rc in
        0) info "Aloft-Build $(installed_build) ist installiert"
           info "Steam-Anmeldung ist gespeichert. steam_password kannst du jetzt aus den Optionen löschen."
           return 0 ;;
        3) warn "Steam: Benutzername oder Passwort falsch" ;;
        4) warn "Das Steam-Konto ${STEAM_USERNAME} besitzt Aloft nicht" ;;
        2) warn "Steam Guard nicht bestätigt - in der Steam-App bestätigen oder E-Mail-Code als steam_guard_code eintragen, dann neu starten" ;;
        *) warn "SteamCMD-Update fehlgeschlagen"
           rm -f "$SERVER_DIR/steamapps/appmanifest_${STEAM_APP_ID}.acf" ;;
    esac
    return 1
}

server_running() {
    pgrep -u steam -f "[A]loft.exe" >/dev/null
}

memory_used_kb() {
    ps -u steam -o rss= 2>/dev/null | awk '{ sum += $1 } END { print sum + 0 }'
}

format_gb() {
    awk -v kb="$1" 'BEGIN { printf "%.1f GB", kb / 1048576 }'
}

world_exists() {
    compgen -G "$GAME_DATA_DIR/*/Saves/w_${WORLD_NAME}" >/dev/null
}

kill_wine() {
    local grace=0
    while pgrep -u steam >/dev/null && (( grace < 5 )); do
        sleep 1
        grace=$(( grace + 1 ))
    done
    pkill -KILL -u steam 2>/dev/null
}

# Neue Welt erzeugen. Aloft.exe beendet sich danach von selbst.
create_world() {
    info "Erzeuge neue Welt \"${WORLD_NAME}\" (Inseln: ${ISLAND_COUNT}, Verderbnis: ${CORRUPTION_COUNT}, Kreativ: ${CREATIVE}) ..."
    : > "$CREATE_LOG"; chown steam:steam "$CREATE_LOG"
    tail -q -n 0 -F "$CREATE_LOG" 2>/dev/null &
    local tail_pid=$!
    (cd "$SERVER_DIR" && exec gosu steam "$PROTON" run "$SERVER_EXE" \
        -batchmode -nographics -server -logFile create.log \
        "create#${WORLD_NAME}#" "islandcount#${ISLAND_COUNT}#" \
        "corruptioncount#${CORRUPTION_COUNT}#" "creative#${CREATIVE}#" \
        "log#ERROR#" "disablevideo#true#") &
    local pid=$! started
    started=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        pause 5
        if (( STOP_REQUESTED )) || (( $(date +%s) - started > CREATE_TIMEOUT )); then
            pkill -INT -u steam -f "[A]loft.exe"; sleep 10; kill_wine
            break
        fi
        # Manche Versionen beenden sich nach dem Erzeugen nicht von selbst
        if world_exists && grep -qiE "Server Ready|world (created|saved)" "$CREATE_LOG"; then
            sleep 15
            pkill -INT -u steam -f "[A]loft.exe"; sleep 10; kill_wine
            break
        fi
    done
    wait "$pid" 2>/dev/null
    kill "$tail_pid" 2>/dev/null; wait "$tail_pid" 2>/dev/null
    (( STOP_REQUESTED )) && return 1
    world_exists || fatal "Welt wurde nicht erzeugt - create.log oben prüfen"
    info "Welt \"${WORLD_NAME}\" erzeugt"
}

start_server() {
    local args=(-batchmode -nographics -server -logFile server.log
        "load#${WORLD_NAME}#" "servername#${SERVER_NAME}#" "log#ERROR#"
        "isvisible#${VISIBLE}#" "privateislands#${PRIVATE_ISLANDS}#"
        "playercount#${MAX_PLAYERS}#" "serverport#${SERVER_PORT}#" "disablevideo#true#")
    local id
    for id in $ADMIN_STEAM_IDS; do args+=("admin#${id}#"); done

    info "Starte Aloft-Server \"${SERVER_NAME}\" (Welt ${WORLD_NAME}, ${MAX_PLAYERS} Plätze, Port ${SERVER_PORT}, sichtbar: ${VISIBLE})"
    : > "$SERVER_LOG"; chown steam:steam "$SERVER_LOG"
    rm -f "$ROOM_CODE_FILE"
    ROOM_CODE=""
    tail -q -n 0 -F "$SERVER_LOG" 2>/dev/null &
    TAIL_PID=$!
    (cd "$SERVER_DIR" && exec gosu steam "$PROTON" run "$SERVER_EXE" "${args[@]}") &
    SERVER_PID=$!
    SERVER_STARTED_AT=$(date +%s)
}

stop_server() {
    if server_running; then
        info "Fahre Server herunter (Spielstand wird gespeichert) ..."
        pkill -INT -u steam -f "[A]loft.exe"
        local waited=0
        while server_running && (( waited < 90 )); do
            sleep 2
            waited=$(( waited + 2 ))
        done
        if server_running; then
            warn "Server reagiert nicht - beende ihn hart"
            pkill -TERM -u steam -f "[A]loft.exe"
            sleep 10
        fi
    fi
    kill_wine
    wait "$SERVER_PID" 2>/dev/null
    if [[ -n "$TAIL_PID" ]]; then
        kill "$TAIL_PID" 2>/dev/null
        wait "$TAIL_PID" 2>/dev/null
        TAIL_PID=""
    fi
}

notify() {
    [[ "$NOTIFY_FRIEND_CODE" == true && -n "${SUPERVISOR_TOKEN:-}" ]] || return 0
    curl -fsS --max-time 10 -X POST \
        -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" -H "Content-Type: application/json" \
        -d "$(jq -n --arg t "$1" --arg m "$2" '{title: $t, message: $m, notification_id: "aloft_server"}')" \
        http://supervisor/core/api/services/persistent_notification/create >/dev/null 2>&1 \
        || warn "Benachrichtigung an Home Assistant fehlgeschlagen"
}

check_room_code() {
    [[ -s "$ROOM_CODE_FILE" ]] || return 0
    local code
    code=$(tr -d '\r\n\t ' < "$ROOM_CODE_FILE")
    [[ -n "$code" && "$code" != "$ROOM_CODE" ]] || return 0
    ROOM_CODE=$code
    printf '%s\n' "$code" > "$CONFIG_DIR/friend_code.txt"
    info "=== Friend Code: ${code} === (Mehrspieler → Spiel beitreten → Friend Code eingeben)"
    notify "Aloft-Server online" "Friend Code: **${code}**

Aloft → Mehrspieler → Spiel beitreten → Friend Code eingeben. Der Code ändert sich bei jedem Neustart."
}

# Rückgabe über $MONITOR_RESULT: stop | crash | memory
monitor_server() {
    local limit_kb=$(( MEMORY_LIMIT_GB * 1024 * 1024 ))
    local ready=0 strikes=0 last_status=0 now used
    while true; do
        pause "$CHECK_INTERVAL"
        now=$(date +%s)
        if (( STOP_REQUESTED )); then MONITOR_RESULT=stop; return; fi
        if ! server_running; then MONITOR_RESULT=crash; return; fi

        if (( ! ready )); then
            if grep -q "Server Ready" "$SERVER_LOG" 2>/dev/null || [[ -s "$ROOM_CODE_FILE" ]]; then
                ready=1
                info "Server ist bereit"
            elif (( now - SERVER_STARTED_AT > STARTUP_TIMEOUT )); then
                warn "Server meldet nach $(( STARTUP_TIMEOUT / 60 )) Minuten noch nicht \"Server Ready\" - Log prüfen"
                SERVER_STARTED_AT=$now
            fi
        fi
        check_room_code

        used=$(memory_used_kb)
        if (( used > limit_kb )); then
            strikes=$(( strikes + 1 ))
            warn "RAM-Verbrauch $(format_gb "$used") über dem Limit von ${MEMORY_LIMIT_GB} GB (${strikes}/${MEMORY_STRIKES})"
            if (( strikes >= MEMORY_STRIKES )); then MONITOR_RESULT=memory; return; fi
        else
            strikes=0
        fi

        if (( ready && now - last_status >= STATUS_INTERVAL )); then
            last_status=$now
            info "Status: RAM $(format_gb "$used") / ${MEMORY_LIMIT_GB} GB, Friend Code ${ROOM_CODE:-?}"
        fi
    done
}

main() {
    read_options
    prepare_dirs
    info "RAM-Limit: ${MEMORY_LIMIT_GB} GB, automatische Updates: ${AUTO_UPDATE}"

    if [[ "$AUTO_UPDATE" == true || ! -f "$SERVER_DIR/$SERVER_EXE" ]]; then
        if ! update_server; then
            (( STOP_REQUESTED )) && exit 0
            [[ -f "$SERVER_DIR/$SERVER_EXE" ]] || fatal "Aloft konnte nicht heruntergeladen werden"
            warn "Update fehlgeschlagen - starte vorhandene Version"
        fi
    fi
    # Ohne Steam-Client erwartet Steamworks die App-ID in steam_appid.txt
    echo "$STEAM_APP_ID" > "$SERVER_DIR/steam_appid.txt"
    chown steam:steam "$SERVER_DIR/steam_appid.txt"

    start_xvfb
    prepare_prefix
    if ! world_exists; then
        create_world || exit 0
    fi

    local crashes=0 memory_restarts=0
    while (( ! STOP_REQUESTED )); do
        start_server
        monitor_server
        stop_server
        case "$MONITOR_RESULT" in
            stop)
                notify "Aloft-Server gestoppt" "Der Aloft-Server ist aus."
                info "Server gestoppt"
                exit 0
                ;;
            crash)
                if (( $(date +%s) - SERVER_STARTED_AT < 300 )); then
                    crashes=$(( crashes + 1 ))
                else
                    crashes=1
                fi
                (( crashes >= 3 )) && fatal "Server stürzt wiederholt kurz nach dem Start ab - Log prüfen"
                warn "Server hat sich unerwartet beendet - Neustart in 10 Sekunden"
                pause 10
                ;;
            memory)
                if (( $(date +%s) - SERVER_STARTED_AT < 900 )); then
                    memory_restarts=$(( memory_restarts + 1 ))
                else
                    memory_restarts=1
                fi
                (( memory_restarts >= 2 )) \
                    && fatal "RAM-Limit von ${MEMORY_LIMIT_GB} GB reicht nicht - memory_limit_gb erhöhen"
                warn "RAM-Limit von ${MEMORY_LIMIT_GB} GB dauerhaft überschritten - Server wird neu gestartet"
                ;;
        esac
    done
    info "Server gestoppt"
}

main "$@"
