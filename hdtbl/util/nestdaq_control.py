"""Synchronous NestDAQ controls using redis-py."""

from __future__ import annotations

from contextlib import contextmanager
import fcntl
import json
import logging
import math
from pathlib import Path
import re
import os
import redis
import time
from typing import Collection, Dict, Iterator, Optional, Set, Union


LOG = logging.getLogger(__name__)
HERE = Path(__file__).resolve().parent
COUNTER_KEY = "run_info:run_number"
COMMENT_KEY = "run_info:run_comment"
ACTIVE_KEY = "run_info:dcon_fixed:active_run"
MAX_RUN_NUMBER = 9223372036854775807
STABLE_STATES = frozenset(("IDLE", "DEVICE READY", "READY", "RUNNING"))
TRANSITIONS = frozenset(("CONNECT", "INIT TASK", "RUN", "STOP", "RESET TASK", "RESET DEVICE", "END"))

# The same two Redis keys and atomic update protocol are used by dcon-fixed.sh.
RUN_ACCOUNTING = """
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
"""


class DaqError(RuntimeError):
    """A DAQ operation could not complete."""


class RedisError(DaqError):
    """A Redis command failed or its reply was unusable."""


class StateTimeout(DaqError):
    """The expected state was not observed before the deadline."""

    def __init__(self, expected: str, states: Dict[str, Optional[str]]) -> None:
        self.expected = expected
        self.states = states.copy()
        details = ", ".join(f"{name}={state or 'NULL'}" for name, state in states.items())
        super().__init__(f"Timed out waiting for {expected}. {details or 'No DAQ devices found.'}")


class DaqController:
    """Control the local NestDAQ Redis endpoint.

    The defaults match dcon-fixed.sh. timeout is the maximum wait for each
    state, in seconds. The controller takes its lock per mutating operation.
    """

    def __init__(
        self, *, timeout: float = 30, poll_interval: float = 1,
        host: str = "127.0.0.1", port: int = 6379,
        lock_path: Optional[Union[str, Path]] = None,
    ) -> None:
        if not math.isfinite(timeout) or timeout <= 0:
            raise ValueError("timeout must be a positive number of seconds")
        if not math.isfinite(poll_interval) or poll_interval <= 0:
            raise ValueError("poll_interval must be a positive number of seconds")
        self._clients = {
            db: redis.Redis(
                host=host, port=port, db=db, decode_responses=True,
                password=os.environ.get("REDISCLI_AUTH"), socket_connect_timeout=5,
                socket_timeout=5, retry=redis.retry.Retry(redis.backoff.NoBackoff(), 0),
            )
            for db in (0, 1)
        }
        self.lock_path = Path(lock_path) if lock_path is not None else HERE / ".nestdaq-transition.lock"
        self.timeout = timeout
        self.poll_interval = poll_interval

    def status(self) -> Dict[str, Optional[str]]:
        """Return the current state by device name. Missing states are None."""
        return self._read_states()

    def change_state(
        self, transition: str, *, service: str = "all", instance_number: Union[int, str] = "all",
    ) -> int:
        """Publish one transition and return the subscriber count."""
        if transition not in TRANSITIONS:
            raise ValueError(f"Unknown transition: {transition}")
        if not isinstance(service, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+", service):
            raise ValueError("Invalid service name")
        instance = "all"
        if instance_number != "all":
            index = str(instance_number)
            if service == "all" or not re.fullmatch(r"[0-9]+", index):
                raise ValueError("An instance number requires a specific service and a numeric index")
            instance = f"{service}:{service}-{index}"
        if transition != "END" and (service != "all" or instance != "all"):
            raise ValueError("Only END supports a specific service or instance")
        with self._control_lock():
            return self._publish(transition, service, instance)

    def start_run(self) -> int:
        """Bring all devices to RUNNING and return the tracked run number."""
        roster: Set[str] = set()
        with self._control_lock():
            state = self._wait_for(STABLE_STATES, roster)
            if state in ("DEVICE READY", "READY") and self._redis(0, "GET", ACTIVE_KEY):
                raise DaqError("The previous run is still open. Finish it with stop_run() first.")
            if state == "IDLE":
                self._account("finish")
            self._account("validate")
            for current, command, expected in (
                ("IDLE", "CONNECT", "DEVICE READY"),
                ("DEVICE READY", "INIT TASK", "READY"),
                ("READY", "RUN", "RUNNING"),
            ):
                if state == current:
                    state = self._transition_to(command, expected, roster)
            number = self._account("mark")
            if number is None:
                raise RedisError("Run tracking returned no run number")
            return number

    def stop_run(self) -> Optional[int]:
        """Bring all devices to IDLE and return the new counter, if advanced."""
        roster: Set[str] = set()
        with self._control_lock():
            state = self._wait_for(STABLE_STATES, roster)
            accounting_error = None
            if state == "RUNNING":
                try:
                    self._account("mark")
                except RedisError as exc:
                    accounting_error = exc
            for current, command, expected in (
                ("RUNNING", "STOP", "READY"),
                ("READY", "RESET TASK", "DEVICE READY"),
                ("DEVICE READY", "RESET DEVICE", "IDLE"),
            ):
                if state == current:
                    state = self._transition_to(command, expected, roster)
            try:
                number = self._account("finish")
            except RedisError as exc:
                raise RedisError(f"DAQ is IDLE, but run-number tracking failed: {exc}") from exc
            if accounting_error:
                raise RedisError(f"DAQ is IDLE, but run-number tracking failed: {accounting_error}") from accounting_error
            return number

    def get_run_comment(self) -> Optional[str]:
        """Return the current comment, or None if the key is unset."""
        return self._redis(0, "GET", COMMENT_KEY)

    def set_run_comment(self, comment: str) -> None:
        """Store the supplied text verbatim in DB 0."""
        if not isinstance(comment, str):
            raise TypeError("comment must be a string")
        self._redis(0, "SET", COMMENT_KEY, comment)

    def get_run_number(self) -> Optional[int]:
        """Read the stored run number, or None if it has never been set."""
        value = self._redis(0, "GET", COUNTER_KEY)
        if not value:
            return None
        try:
            return self._parse_number(value)
        except ValueError as exc:
            raise RedisError(f"Invalid stored run number: {exc}") from exc

    def set_run_number(self, number: Union[int, str]) -> int:
        """Set the run counter while all devices are IDLE."""
        value = self._parse_number(number)
        with self._control_lock():
            self._wait_for(("IDLE",), set())
            self._account("set", str(value))
        return value

    @staticmethod
    def _parse_number(number: Union[int, str]) -> int:
        text = str(number)
        if not re.fullmatch(r"[0-9]+", text):
            raise ValueError("The run number must be a nonnegative integer")
        digits = text.lstrip("0") or "0"
        if len(digits) > 19 or int(digits) > MAX_RUN_NUMBER:
            raise ValueError("The run number exceeds the Redis signed integer range")
        return int(digits)

    @contextmanager
    def _control_lock(self) -> Iterator[None]:
        try:
            lock = self.lock_path.open("a")
        except OSError as exc:
            raise DaqError(f"Cannot open the DAQ control lock: {exc}") from exc
        with lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise DaqError("Another dcon control command is running") from exc
            except OSError as exc:
                raise DaqError(f"Cannot lock DAQ controls: {exc}") from exc
            yield

    def _redis(self, db: int, command: str, *args: str):
        try:
            return self._clients[db].execute_command(command, *args)
        except (redis.RedisError, UnicodeError) as exc:
            raise RedisError(f"Redis DB {db} {command} failed: {exc}") from exc

    def _publish(self, transition: str, service: str = "all", instance: str = "all") -> int:
        payload = json.dumps({
            "command": "change_state", "value": transition,
            "services": [service], "instances": [instance],
        })
        reply = self._redis(0, "PUBLISH", "daqctl", payload)
        if reply <= 0:
            raise RedisError(f"{transition} delivery was not confirmed (subscriber count: {reply})")
        LOG.info("Published %s to daqctl (%s subscribers)", transition, reply)
        return reply

    def _read_states(self, roster: Optional[Set[str]] = None) -> Dict[str, Optional[str]]:
        discovered = set()
        try:
            keys = list(self._clients[0].scan_iter(match="daq_service:*:health"))
        except (redis.RedisError, UnicodeError) as exc:
            raise RedisError(f"Redis DB 0 SCAN failed: {exc}") from exc
        for key in keys:
            match = re.fullmatch(r"daq_service:[^:]+:(.+):health", key)
            if not match:
                raise RedisError(f"Unexpected health key: {key}")
            discovered.add(match[1])
        if roster is not None:
            roster.update(discovered)
        names = sorted(discovered if roster is None else roster)
        if not names:
            return {}
        states = self._redis(1, "HMGET", "metrics:state", *names)
        if len(states) != len(names):
            raise RedisError("Redis returned an incomplete device-state response")
        return {
            name: (state or None) if name in discovered else None
            for name, state in zip(names, states)
        }

    def _wait_for(self, expected: Collection[str], roster: Set[str]) -> str:
        deadline = time.monotonic() + self.timeout
        while True:
            states = self._read_states(roster)
            values = set(states.values())
            if len(values) == 1:
                current = next(iter(values))
                if current is not None and current in expected:
                    return current
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise StateTimeout(" or ".join(sorted(expected)), states)
            time.sleep(min(self.poll_interval, remaining))

    def _transition_to(self, transition: str, expected: str, roster: Set[str]) -> str:
        self._publish(transition)
        return self._wait_for((expected,), roster)

    def _account(self, operation: str, number: str = "") -> Optional[int]:
        value = self._redis(0, "EVAL", RUN_ACCOUNTING, "2", COUNTER_KEY, ACTIVE_KEY, operation, number)
        if operation == "finish" and value == "UNCHANGED":
            return None
        prefix = {"validate": "RUN:", "mark": "RUN:", "finish": "NEXT:", "set": "SET:"}[operation]
        if value.startswith(prefix):
            try:
                return self._parse_number(value[len(prefix):])
            except ValueError as exc:
                raise RedisError(f"Invalid run-number response: {exc}") from exc
        raise RedisError(f"Unexpected run-number response: {value}")
