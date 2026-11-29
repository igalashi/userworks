#!/usr/bin/env bash

delay=180
sound_file=

usage() {
    printf 'Usage: %s [-t|--delay SECONDS] [--sound WAV_FILE]\n' "${0##*/}"
    printf 'After SECONDS in RUNNING (default: 180), stop the DAQ and reset it to IDLE.\n'
    printf 'Without --sound, play three generated beeps through aplay.\n'
}

log() {
    printf '[%(%F %T)T] %s\n' -1 "$*" >&2
}

while (( $# )); do
    case $1 in
        -t|--delay)
            if [[ ! ${2-} =~ ^[0-9]{1,9}$ ]]; then
                printf '%s requires a nonnegative number of seconds.\n' "$1" >&2
                exit 2
            fi
            delay=$((10#$2))
            shift 2
            ;;
        --sound)
            if [[ -z ${2-} ]]; then
                printf '%s requires a WAV file path.\n' "$1" >&2
                exit 2
            fi
            sound_file=$2
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage >&2
            exit 2
            ;;
    esac
done

for dependency in redis-cli aplay timeout awk; do
    if ! command -v "$dependency" >/dev/null; then
        log "Required command is missing: $dependency"
        exit 1
    fi
done

if [[ -n $sound_file && ( ! -f $sound_file || ! -r $sound_file ) ]]; then
    log "Cannot read WAV file: $sound_file"
    exit 1
fi

redis() {
    timeout 3s redis-cli --raw "$@"
}

# Read the shared device state. Use MIXED while states differ or are missing.
read_daq_state() {
    local keys key instance states state first_state state_count=0
    local -A seen=()
    local -a instances=()

    daq_state=MIXED
    keys=$(redis -n 0 --scan --pattern 'daq_service:*:health') || return 1
    if [[ -n $keys ]]; then
        while IFS= read -r key; do
            [[ $key == daq_service:*:health ]] || return 1
            instance=${key%:health}
            instance=${instance#daq_service:*:}
            [[ -n $instance ]] || return 1
            if [[ ! ${seen["$instance"]+present} ]]; then
                seen["$instance"]=1
                instances+=("$instance")
            fi
        done <<< "$keys"
    fi

    if $shutting_down; then
        for instance in "${shutdown_instances[@]}"; do
            if [[ ! ${seen["$instance"]+present} ]]; then
                return 0
            fi
        done
    fi
    (( ${#instances[@]} )) || return 0
    current_instances=("${instances[@]}")

    states=$(redis -n 1 HMGET metrics:state "${instances[@]}") || return 1
    case $states in
        ERR\ *|NOAUTH\ *|NOPERM\ *|WRONGTYPE\ *|LOADING\ *|BUSY\ *|MOVED\ *|ASK\ *|CLUSTERDOWN\ *)
            return 1
            ;;
    esac
    first_state=${states%%$'\n'*}
    while IFS= read -r state; do
        [[ -n $state && $state == "$first_state" ]] || return 0
        (( state_count += 1 ))
    done <<< "$states"
    if (( state_count == ${#instances[@]} )); then
        daq_state=$first_state
    fi
    return 0
}

play_alarm() {
    if [[ -n $sound_file ]]; then
        timeout 30s aplay -q -- "$sound_file"
    else
        LC_ALL=C awk 'BEGIN {
            for (sample = 0; sample < 8800; sample++) {
                pulse = sample % 3200
                amplitude = pulse < 1800 ? 40 : 0
                printf "%c", int(128 + amplitude * sin(sample * 0.691150384))
            }
        }' | timeout 30s aplay -q -t raw -f U8 -r 8000 -c 1
    fi
}

shutdown_step() {
    local command step subscribers message
    case $daq_state in
        RUNNING)      step=1; command=STOP ;;
        READY)        step=2; command='RESET TASK' ;;
        'DEVICE READY') step=3; command='RESET DEVICE' ;;
        IDLE)
            log 'All DAQ devices are IDLE. Ready for the next run.'
            shutting_down=false
            shutdown_instances=()
            deadline=
            return
            ;;
        *)
            if (( now >= report_after )); then
                log 'Waiting for all DAQ devices to reach the same shutdown state.'
                report_after=$((now + 1500))
            fi
            return
            ;;
    esac

    # Retry only while every device is still at the source state of this step.
    if (( step < last_step || (step == last_step && now < retry_after) )); then
        return
    fi
    printf -v message '{"command":"change_state","value":"%s","services":["all"],"instances":["all"]}' "$command"
    if subscribers=$(redis -n 0 PUBLISH daqctl "$message") &&
        [[ $subscribers =~ ^[1-9][0-9]*$ ]]; then
        last_step=$step
        retry_after=$((now + 1500))
        log "$command published to daqctl ($subscribers subscribers)."
    else
        log "$command delivery could not be confirmed. Will retry if the device state is unchanged."
    fi
}

deadline=
shutting_down=false
shutdown_instances=()
current_instances=()
last_step=0
retry_after=0
redis_unavailable=false
delay_centiseconds=$((delay * 100))

trap 'exit 0' INT TERM
log "Watching DAQ devices. STOP delay: ${delay}s."

while true; do
    if ! read_daq_state; then
        if ! $redis_unavailable; then
            log 'Could not read DAQ state from Redis. Any pending countdown is cleared.'
            redis_unavailable=true
        fi
        deadline=
    else
        redis_unavailable=false
        if ! read -r uptime _ < /proc/uptime; then
            log 'Cannot read the monotonic clock from /proc/uptime.'
            exit 1
        fi
        now=$((10#${uptime/./}))
        if $shutting_down; then
            shutdown_step
        elif [[ $daq_state == RUNNING ]]; then
            if [[ -z $deadline ]]; then
                deadline=$((now + delay_centiseconds))
                log "All devices are RUNNING. Starting a ${delay}s countdown."
            fi
            if (( now >= deadline )); then
                shutting_down=true
                shutdown_instances=("${current_instances[@]}")
                last_step=0
                retry_after=0
                report_after=$((now + 1500))
                (play_alarm || log 'aplay failed to play the alarm.') &
                shutdown_step
            fi
        elif [[ -n $deadline ]]; then
            log 'The DAQ left RUNNING before shutdown began. Countdown cleared.'
            deadline=
        fi
    fi
    sleep 1
done
