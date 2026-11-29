#!/usr/bin/env bash

export LC_ALL=C
wait_seconds=30
counter_key=run_info:run_number
comment_key=run_info:run_comment
active_key=run_info:dcon_fixed:active_run

usage() {
    cat <<'USAGE'
Usage: dcon-fixed.sh [--timeout SECONDS] [COMMAND [ARGUMENTS]]
  status                          Show device states (default).
  rstart | rstop                  Start a run or stop and reset it to IDLE.
  initdev | inittask | run | stop | resettask | resetdev
                                  Publish a single transition.
  end [SERVICE [INSTANCE_NUMBER]] Publish END for the selected targets.
  run-number [NUMBER]             Show or set the run number.
  comment [TEXT]                  Show or set the run comment.
  --timeout SECONDS               Per-state timeout for rstart/rstop (default: 30).
USAGE
}

fail() {
    printf 'dcon-fixed: %s\n' "$*" >&2
    exit 1
}

bad_usage() {
    printf 'dcon-fixed: %s\n' "$*" >&2
    exit 2
}

while (( $# )); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        -t|--timeout)
            [[ ${2-} =~ ^[0-9]{1,6}$ ]] && (( 10#$2 > 0 )) ||
                bad_usage 'The timeout must be a positive number of seconds (up to six digits).'
            wait_seconds=$((10#$2))
            shift 2
            ;;
        -*) bad_usage "Unknown option: $1" ;;
        *) break ;;
    esac
done

command_name=${1-status}
if (( $# )); then shift; fi
case $command_name in
    status|rstart|rstop|initdev|inittask|run|stop|resettask|resetdev)
        (( $# == 0 )) || bad_usage "$command_name takes no arguments."
        ;;
    end)
        (( $# <= 2 )) || bad_usage 'Usage: end [SERVICE [INSTANCE_NUMBER]].'
        ;;
    run-number)
        (( $# <= 1 )) || bad_usage 'Usage: run-number [NUMBER].'
        ;;
    comment)
        if [[ ${1-} == -- ]]; then shift; fi
        (( $# <= 1 )) || bad_usage 'Usage: comment [TEXT].'
        ;;
    *) bad_usage "Unknown command: $command_name" ;;
esac

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || fail 'Cannot locate the script directory.'
redis_cli=$(command -v redis-cli) || redis_cli=$script_dir/../../../../bin/redis-cli
[[ -x $redis_cli ]] || fail 'redis-cli is missing from PATH and the NestDAQ bin directory.'
command -v timeout >/dev/null || fail 'The timeout command is required.'

# Preserve empty HMGET fields and check server errors from redis-cli versions
# that return zero even when Redis reports an error.
redis_call() {
    local db=$1 output
    shift
    if ! output=$(timeout -k 1s 5s "$redis_cli" --raw -n "$db" "$@" && printf '\035'); then
        fail "Redis DB $db $1 failed or timed out."
    fi
    redis_reply=${output%$'\035'}
    redis_reply=${redis_reply%$'\n'}
    case $redis_reply in
        ERR\ *|NOAUTH\ *|NOPERM\ *|WRONGTYPE\ *|LOADING\ *|BUSY\ *|MOVED\ *|ASK\ *|CLUSTERDOWN\ *|READONLY\ *|MISCONF\ *|OOM\ *|'(error)'\ *)
            fail "Redis DB $db $1 returned: $redis_reply"
            ;;
    esac
}

publish() {
    local transition=$1 service=${2-all} instance=${3-all} payload
    printf -v payload '{"command":"change_state","value":"%s","services":["%s"],"instances":["%s"]}' \
        "$transition" "$service" "$instance"
    redis_call 0 PUBLISH daqctl "$payload"
    [[ $redis_reply =~ ^[1-9][0-9]*$ ]] ||
        fail "$transition delivery was not confirmed (subscriber count: ${redis_reply:-unknown})."
    printf 'Published %s to daqctl (%s subscribers).\n' "$transition" "$redis_reply"
}

lock_mutation() {
    command -v flock >/dev/null || fail 'The flock command is required for control commands.'
    { exec {lock_fd}>>"$script_dir/.nestdaq-transition.lock"; } || fail 'Cannot open the DAQ control lock.'
    flock -n "$lock_fd" || fail 'Another dcon-fixed control command is running.'
}

devices=()
states=()
roster=()

read_states() {
    local track=$1 keys key device index
    local -a discovered=()
    local -A present=() tracked=()
    redis_call 0 --scan --pattern 'daq_service:*:health'
    keys=$redis_reply
    if [[ -n $keys ]]; then
        while IFS= read -r key; do
            [[ $key == daq_service:*:*:health ]] || fail "Unexpected health key: $key"
            device=${key%:health}
            device=${device#daq_service:*:}
            [[ -n $device ]] || fail "Missing device name in health key: $key"
            if [[ ! ${present["$device"]+yes} ]]; then
                present["$device"]=1
                discovered+=("$device")
            fi
        done <<< "$keys"
    fi

    devices=("${discovered[@]}")
    if [[ $track == yes ]]; then
        for device in "${roster[@]}"; do tracked["$device"]=1; done
        for device in "${discovered[@]}"; do
            if [[ ! ${tracked["$device"]+yes} ]]; then roster+=("$device"); fi
        done
        devices=("${roster[@]}")
    fi

    states=()
    uniform_state=
    (( ${#devices[@]} )) || return 0
    redis_call 1 HMGET metrics:state "${devices[@]}"
    mapfile -t states <<< "$redis_reply"
    (( ${#states[@]} == ${#devices[@]} )) || fail 'Redis returned an incomplete device-state response.'
    for index in "${!devices[@]}"; do
        device=${devices[index]}
        if [[ ! ${present["$device"]+yes} ]]; then states[index]=; fi
    done

    [[ -n ${states[0]} ]] || return 0
    for device in "${states[@]}"; do
        [[ $device == "${states[0]}" ]] || return 0
    done
    uniform_state=${states[0]}
}

show_states() {
    local index
    if (( ${#devices[@]} == 0 )); then printf 'No DAQ devices found.\n'; fi
    for index in "${!devices[@]}"; do
        printf '%s : %s\n' "${states[index]:-NULL}" "${devices[index]}"
    done
}

read_clock() {
    local uptime
    read -r uptime _ < /proc/uptime || fail 'Cannot read the monotonic clock.'
    now=$((10#${uptime/./}))
}

wait_for_state() {
    local expected=$1 description=$1 deadline
    if [[ $expected == stable ]]; then description='IDLE, DEVICE READY, READY, or RUNNING (all devices)'; fi
    read_clock
    deadline=$((now + wait_seconds * 100))
    while true; do
        read_states yes
        if [[ $uniform_state == "$expected" ]]; then
            return 0
        fi
        if [[ $expected == stable ]]; then
            case $uniform_state in IDLE|'DEVICE READY'|READY|RUNNING) return 0 ;; esac
        fi
        read_clock
        if (( now >= deadline )); then
            show_states >&2
            fail "Timed out waiting for $description."
        fi
        sleep 1
    done
}

transition_to() {
    publish "$1"
    wait_for_state "$2"
}

# Record the run before STOP, then increment and clear the marker atomically
# when all devices are IDLE. Retrying rstop can finish an interrupted stop.
run_accounting() {
    local operation=$1
    redis_call 0 EVAL '
        local counter = redis.call("GET", KEYS[1]) or "0"
        local active = redis.call("GET", KEYS[2])
        if ARGV[1] == "set" then
            redis.call("SET", KEYS[1], ARGV[2])
            redis.call("DEL", KEYS[2])
            return "SET:" .. ARGV[2]
        end
        if active and active ~= counter then
            return redis.error_reply("ERR run number changed outside dcon-fixed during an active run")
        end
        if ARGV[1] == "mark" or ARGV[1] == "validate" then
            if not string.match(counter, "^%d+$") or (#counter > 1 and string.sub(counter, 1, 1) == "0") then
                return redis.error_reply("ERR run number is not a nonnegative Redis integer")
            end
            if #counter > 19 or (#counter == 19 and counter >= "9223372036854775807") then
                return redis.error_reply("ERR run number is too large to advance")
            end
            if ARGV[1] == "mark" and not active then redis.call("SET", KEYS[2], counter) end
            return "RUN:" .. counter
        end
        if not active then return "UNCHANGED" end
        redis.call("INCR", KEYS[1])
        redis.call("DEL", KEYS[2])
        return "NEXT:" .. redis.call("GET", KEYS[1])
    ' 2 "$counter_key" "$active_key" "$operation" "${2-}"
    case $operation:$redis_reply in
        mark:RUN:*|validate:RUN:*|finish:NEXT:*|finish:UNCHANGED|set:SET:*) ;;
        *) fail "Unexpected run-number response: $redis_reply" ;;
    esac
}

finish_run_number() {
    run_accounting finish
    if [[ $redis_reply == NEXT:* ]]; then
        printf 'Next run number: %s\n' "${redis_reply#NEXT:}"
    fi
}

start_run() {
    wait_for_state stable
    if [[ $uniform_state == 'DEVICE READY' || $uniform_state == READY ]]; then
        redis_call 0 GET "$active_key"
        [[ -z $redis_reply ]] || fail 'The previous run is still open. Finish it with rstop first.'
    fi
    if [[ $uniform_state == IDLE ]]; then
        finish_run_number
        run_accounting validate
        transition_to CONNECT 'DEVICE READY'
    else
        run_accounting validate
    fi
    if [[ $uniform_state == 'DEVICE READY' ]]; then transition_to 'INIT TASK' READY; fi
    if [[ $uniform_state == READY ]]; then transition_to RUN RUNNING; fi
    run_accounting mark
    printf 'All DAQ devices are RUNNING. Run number: %s\n' "${redis_reply#RUN:}"
}

stop_run() {
    local accounting_failed=false
    wait_for_state stable
    if [[ $uniform_state == RUNNING ]]; then
        if ! ( run_accounting mark ); then
            printf 'dcon-fixed: Run-number tracking failed. Continuing the DAQ stop.\n' >&2
            accounting_failed=true
        fi
        transition_to STOP READY
    fi
    if [[ $uniform_state == READY ]]; then transition_to 'RESET TASK' 'DEVICE READY'; fi
    if [[ $uniform_state == 'DEVICE READY' ]]; then transition_to 'RESET DEVICE' IDLE; fi
    printf 'All DAQ devices are IDLE.\n'
    finish_run_number
    if $accounting_failed; then fail 'DAQ is IDLE, but run-number tracking failed.'; fi
}

case $command_name in
    status)
        read_states no
        show_states
        (( ${#devices[@]} )) || exit 1
        ;;
    comment)
        if (( $# )); then
            redis_call 0 SET "$comment_key" "$1"
            [[ $redis_reply == OK ]] || fail 'Redis did not confirm the comment update.'
        else
            # Tag the reply so comments starting with Redis error names remain valid.
            redis_call 0 EVAL 'return ":" .. (redis.call("GET", KEYS[1]) or "")' 1 "$comment_key"
            printf '%s\n' "${redis_reply#:}"
        fi
        ;;
    run-number)
        if (( $# )); then
            [[ $1 =~ ^0*([1-9][0-9]*|0)$ ]] || bad_usage 'The run number must be a nonnegative integer.'
            number=${BASH_REMATCH[1]}
            if (( ${#number} > 19 )) ||
                { (( ${#number} == 19 )) && [[ $number > 9223372036854775807 ]]; }; then
                bad_usage 'The run number exceeds the Redis signed integer range.'
            fi
            lock_mutation
            wait_for_state IDLE
            run_accounting set "$number"
            printf 'RUN: %s\n' "${redis_reply#SET:}"
        else
            redis_call 0 GET "$counter_key"
            printf 'RUN: %s\n' "${redis_reply:-(unset)}"
        fi
        ;;
    end)
        service=${1-all}
        instance=all
        [[ $service =~ ^[A-Za-z0-9_.-]+$ ]] || bad_usage 'Invalid service name.'
        if [[ ${2-all} != all ]]; then
            [[ $service != all && $2 =~ ^[0-9]+$ ]] ||
                bad_usage 'An instance number requires a specific service and a numeric index.'
            instance="$service:$service-$2"
        fi
        lock_mutation
        publish END "$service" "$instance"
        ;;
    *)
        lock_mutation
        case $command_name in
            rstart) start_run ;;
            rstop) stop_run ;;
            initdev) publish CONNECT ;;
            inittask) publish 'INIT TASK' ;;
            run) publish RUN ;;
            stop) publish STOP ;;
            resettask) publish 'RESET TASK' ;;
            resetdev) publish 'RESET DEVICE' ;;
        esac
        ;;
esac
