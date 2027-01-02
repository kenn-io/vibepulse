#!/usr/bin/env python3
"""Reads agent spend from agentsview and subscription limits from each vendor's own tool.

Prints one JSON object. The Omarchy panel draws it, and it can be run by hand:

    vibepulse.py usage [--year] [--cached] [--config JSON]
    vibepulse.py limits claude|codex|antigravity

Only the standard library is used, so the plugin runs on Omarchy's own Python.
"""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import http.client
import json
import math
import os
import selectors
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable, Iterable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta
from ipaddress import ip_address
from pathlib import Path
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

MINIMUM_VISIBLE_COST = 0.0001
STATE_VERSION = 1

# The first command after an agentsview upgrade can rebuild its whole archive, and stopping it
# would restart that work on every refresh. The limit only has to end a real hang.
AGENTSVIEW_TIME_LIMIT = 30 * 60
# A server that sends nothing for this long has stopped answering.
SERVER_TIME_LIMIT = 60
# A slow or endless answer would otherwise hold back every later refresh.
SERVER_ANSWER_TIME_LIMIT = 10 * 60
SERVER_ANSWER_SIZE_LIMIT = 64 * 1024 * 1024
# Answers take a few seconds. The limit only has to end a hang.
LIMIT_TIME_LIMIT = 60


class ReportError(Exception):
    """A failure whose message is shown to the user."""

    kind = "failed"


class NoLimits(ReportError):
    """The account reports no limits, so earlier numbers may belong to another account."""

    kind = "noLimits"


class SignedOut(ReportError):
    """Carries the tool's own words, which say how to sign in."""

    kind = "signedOut"


class UsedTheModel(ReportError):
    """The tool spent a model turn instead of answering. It must not be asked again."""

    kind = "usedTheModel"


# --- Running tools ---------------------------------------------------------------------------


def search_paths(environ: dict[str, str] | None = None) -> list[str]:
    """The shell plugin does not get the PATH of an interactive shell."""
    environ = dict(os.environ) if environ is None else environ
    home = environ.get("HOME") or str(Path.home())
    paths = [
        f"{home}/.local/share/mise/shims",
        f"{home}/.local/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
        *(path for path in environ.get("PATH", "").split(":") if path),
    ]
    return list(dict.fromkeys(paths))


def find_executable(name: str, environ: dict[str, str] | None = None) -> str | None:
    for folder in search_paths(environ):
        path = os.path.join(folder, name)
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


_running: set[subprocess.Popen[bytes]] = set()


def _kill(process: subprocess.Popen[bytes]) -> None:
    # A tool can leave children behind that hold its pipes open, so its whole group goes.
    with contextlib.suppress(ProcessLookupError):
        os.killpg(process.pid, signal.SIGKILL)


def _stop(*_: object) -> None:
    """Takes the running tools along when the shell stops this helper."""
    for process in list(_running):
        _kill(process)
    os._exit(128 + signal.SIGTERM)


def run_tool(
    arguments: list[str],
    *,
    time_limit: float,
    request: bytes | None = None,
    is_answered: Callable[[bytes], bool] | None = None,
) -> subprocess.CompletedProcess[bytes]:
    """Runs a tool, optionally sending `request` and keeping its input open until it answers.

    Raises `subprocess.TimeoutExpired` after `time_limit` seconds.
    """
    process = subprocess.Popen(
        arguments,
        stdin=subprocess.DEVNULL if request is None else subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env={**os.environ, "PATH": ":".join(search_paths())},
        start_new_session=True,
    )
    _running.add(process)
    deadline = time.monotonic() + time_limit
    try:
        if request is None or is_answered is None:
            output, errors = process.communicate(request, timeout=time_limit)
            return subprocess.CompletedProcess(arguments, process.returncode, output, errors)
        return _converse(process, arguments, request, is_answered, deadline, time_limit)
    except BaseException:
        _kill(process)
        process.wait()
        raise
    finally:
        _running.discard(process)


def _converse(
    process: subprocess.Popen[bytes],
    arguments: list[str],
    request: bytes,
    is_answered: Callable[[bytes], bool],
    deadline: float,
    time_limit: float,
) -> subprocess.CompletedProcess[bytes]:
    assert process.stdin and process.stdout and process.stderr
    # A tool that already exited explains itself with its status and output.
    with contextlib.suppress(BrokenPipeError):
        process.stdin.write(request)
        process.stdin.flush()
    received = {process.stdout: bytearray(), process.stderr: bytearray()}
    with selectors.DefaultSelector() as selector:
        for pipe, buffer in received.items():
            selector.register(pipe, selectors.EVENT_READ, buffer)
        while selector.get_map():
            events = selector.select(max(0, deadline - time.monotonic()))
            if not events:
                raise subprocess.TimeoutExpired(arguments, time_limit)
            for key, _ in events:
                chunk = os.read(key.fd, 65536)
                if not chunk:
                    selector.unregister(key.fileobj)
                    continue
                key.data.extend(chunk)
                if not process.stdin.closed and is_answered(bytes(received[process.stdout])):
                    with contextlib.suppress(BrokenPipeError):
                        process.stdin.close()
    status = process.wait(timeout=max(0, deadline - time.monotonic()))
    return subprocess.CompletedProcess(
        arguments, status, bytes(received[process.stdout]), bytes(received[process.stderr])
    )


def json_error_reason(text: str | bytes) -> str | None:
    """The explanation in an agentsview JSON error, from either its CLI or its server."""
    try:
        body = json.loads(text)
    except ValueError:
        return None
    if not isinstance(body, dict):
        return None
    # CLI errors carry a category in `error` and the explanation in `message`.
    reasons = (body.get(key) for key in ("message", "detail", "error"))
    return next((reason for reason in reasons if isinstance(reason, str) and reason), None)


def failure_reason(result: subprocess.CompletedProcess[bytes]) -> str:
    """Failed commands can print progress lines before the error, or usage help after it."""
    text = (result.stdout + b"\n" + result.stderr).decode(errors="replace")
    lines = [
        line
        for line in map(str.strip, reversed(text.splitlines()))
        # mise ends its errors with these, which would hide the reason.
        if line and "MISE_VERBOSE=1" not in line and not line.startswith("mise ERROR Version:")
    ]
    reason = (
        next(filter(None, map(json_error_reason, lines)), None)
        or next((line for line in lines if line.lower().startswith("error:")), None)
        or (lines[0] if lines else f"Exited with status {result.returncode}.")
    )
    return reason[len("error: ") :] if reason.lower().startswith("error: ") else reason


# --- Settings --------------------------------------------------------------------------------


@dataclass(frozen=True)
class Config:
    """The widget's entry in shell.json. Unknown keys belong to the panel."""

    agentsview_path: str = ""
    server: str = ""
    server_token_file: str = ""
    include_automated: bool = True
    hidden_agents: frozenset[str] = frozenset()

    @classmethod
    def parse(cls, text: str) -> Config:
        try:
            raw = json.loads(text)
        except ValueError as error:
            raise ReportError(f"The settings are not valid JSON: {error}") from error
        if not isinstance(raw, dict):
            raise ReportError("The settings must be a JSON object.")

        def string(key: str) -> str:
            value = raw.get(key)
            if value is None:
                return ""
            if not isinstance(value, str):
                raise ReportError(f"{key} must be text.")
            return value.strip()

        automated = raw.get("includeAutomated", True)
        if not isinstance(automated, bool):
            raise ReportError("includeAutomated must be true or false.")
        hidden = raw.get("hiddenAgents", [])
        if not isinstance(hidden, list) or not all(isinstance(agent, str) for agent in hidden):
            raise ReportError("hiddenAgents must be a list of agent names.")
        server = string("server").rstrip("/")
        if not automated and not server:
            raise ReportError("Excluding automated sessions needs an AgentsView server.")
        return cls(
            agentsview_path=string("agentsviewPath"),
            server=server,
            server_token_file=string("serverTokenFile"),
            include_automated=automated,
            hidden_agents=frozenset(hidden),
        )


# --- Dates -----------------------------------------------------------------------------------


def system_timezone() -> str:
    name = os.environ.get("TZ", "").lstrip(":")
    if not name:
        _, found, name = os.path.realpath("/etc/localtime").partition("/zoneinfo/")
        if not found:
            return "UTC"
    try:
        ZoneInfo(name)
    except (ZoneInfoNotFoundError, ValueError, OSError):
        return "UTC"
    return name


@dataclass(frozen=True)
class Clock:
    """One moment in one timezone, and the reporting windows that end on its day."""

    now: float
    timezone: str

    @property
    def today(self) -> date:
        return datetime.fromtimestamp(self.now, ZoneInfo(self.timezone)).date()

    @property
    def recent_start(self) -> date:
        return self.today - timedelta(days=29)

    @property
    def year_start(self) -> date:
        """The first day of the twelve calendar months that end with this one."""
        return self.today.replace(year=self.today.year - 1, day=1) + timedelta(
            days=_days_in_month(self.today.year - 1, self.today.month)
        )

    def start_of(self, day: date) -> float:
        return datetime(day.year, day.month, day.day, tzinfo=ZoneInfo(self.timezone)).timestamp()


def _days_in_month(year: int, month: int) -> int:
    first = date(year, month, 1)
    return ((first + timedelta(days=31)).replace(day=1) - first).days


# --- Reading spend ---------------------------------------------------------------------------


@dataclass
class DayUsage:
    cost: float
    models: dict[str, float] = field(default_factory=dict)
    machines: dict[str, float] = field(default_factory=dict)


@dataclass
class Discovery:
    agents: list[str]
    machine_labels: dict[str, str]


def parse_number(value: Any) -> float | None:
    if isinstance(value, dict):
        micros = parse_number(value.get("microdollars"))
        return None if micros is None else micros / 1_000_000
    if isinstance(value, bool) or not isinstance(value, (int, float, str)):
        return None
    try:
        number = float(value)
    except (ValueError, OverflowError):
        return None
    return number if math.isfinite(number) else None


def _parse_report(data: bytes) -> tuple[dict[str, Any], list[Any]]:
    try:
        report = json.loads(data)
    except ValueError as error:
        raise ReportError("agentsview returned invalid JSON.") from error
    if not isinstance(report, dict) or not isinstance(report.get("daily"), list):
        raise ReportError("agentsview returned a report without daily usage.")
    return report, report["daily"]


def parse_discovery(data: bytes) -> Discovery:
    """Agents with positive total cost. A malformed breakdown is skipped, not fatal."""
    report, rows = _parse_report(data)
    costs: dict[str, float] = {}
    for row in rows:
        breakdowns = row.get("agentBreakdowns") if isinstance(row, dict) else None
        for item in breakdowns if isinstance(breakdowns, list) else []:
            if not isinstance(item, dict):
                continue
            agent, cost = item.get("agent"), parse_number(item.get("cost"))
            if isinstance(agent, str) and agent and cost is not None:
                costs[agent] = costs.get(agent, 0) + cost
    return Discovery(
        agents=sorted(agent for agent, cost in costs.items() if cost > 0),
        machine_labels=parse_machine_labels(report),
    )


def parse_machine_labels(report: dict[str, Any]) -> dict[str, str]:
    labels = report.get("machine_labels")
    if not isinstance(labels, dict):
        return {}
    return {key: label for key, label in labels.items() if isinstance(label, str) and label}


def parse_days(data: bytes) -> dict[str, DayUsage]:
    """Usage by ISO date. One malformed row fails the report, so a total is never too low."""

    def breakdown(row: dict[str, Any], key: str, name_key: str) -> dict[str, float]:
        costs: dict[str, float] = {}
        for item in row.get(key) or []:
            # Usage from an account rather than a machine has an empty machine name.
            name, cost = item[name_key], parse_number(item["cost"])
            if not isinstance(name, str) or cost is None:
                raise TypeError(key)
            costs[name] = costs.get(name, 0) + cost
        return costs

    days: dict[str, DayUsage] = {}
    for row in _parse_report(data)[1]:
        try:
            key = date.fromisoformat(row["date"]).isoformat()
            cost = parse_number(row["totalCost"])
            if cost is None:
                raise TypeError("totalCost")
            days[key] = DayUsage(
                cost=cost,
                models=breakdown(row, "modelBreakdowns", "modelName"),
                machines=breakdown(row, "machineBreakdowns", "machineName"),
            )
        except (KeyError, TypeError, ValueError, AttributeError) as error:
            raise ReportError("agentsview returned a usage row VibePulse can't read.") from error
    return days


class CommandSource:
    """The local agentsview command, which always includes automated sessions."""

    def __init__(self, config: Config, timezone: str) -> None:
        self.timezone = timezone
        self.executable = self._resolve(config.agentsview_path)

    @staticmethod
    def _resolve(configured: str) -> str:
        if configured:
            path = os.path.expanduser(configured)
            if os.path.isfile(path) and os.access(path, os.X_OK):
                return path
            raise ReportError(f"agentsviewPath is not a program: {path}")
        found = find_executable("agentsview")
        if not found:
            raise ReportError("agentsview not found. Install it from https://agentsview.io.")
        return found

    def discover(self, since: date) -> Discovery:
        return parse_discovery(self._report(since))

    def days(self, agent: str, since: date) -> dict[str, DayUsage]:
        # Discovery has just synced, so the reports for each agent need not.
        return parse_days(self._report(since, "--agent", agent, "--no-sync"))

    def _report(self, since: date, *extra: str) -> bytes:
        arguments = [
            self.executable, "report", "usage", "daily", "--format", "json", "--breakdown",
            "--since", since.isoformat(), "--timezone", self.timezone, *extra,
        ]  # fmt: skip
        try:
            result = run_tool(arguments, time_limit=AGENTSVIEW_TIME_LIMIT)
        except subprocess.TimeoutExpired as error:
            raise ReportError("agentsview did not finish within 30 minutes.") from error
        except OSError as error:
            raise ReportError(f"agentsview could not start: {error.strerror}.") from error
        if result.returncode != 0:
            raise ReportError(failure_reason(result))
        return result.stdout


class ServerSource:
    """An AgentsView server."""

    def __init__(self, config: Config, timezone: str) -> None:
        self.timezone = timezone
        self.config = config
        self.token = self._read_token(config)

    @staticmethod
    def _read_token(config: Config) -> str:
        url = urllib.parse.urlsplit(config.server)
        if url.scheme not in ("http", "https") or not url.hostname:
            raise ReportError(f"Invalid AgentsView server URL: {config.server}")
        if not config.server_token_file:
            return ""
        if url.scheme != "https" and not is_loopback(url.hostname):
            raise ReportError("Use HTTPS to send a server token to another computer.")
        path = Path(config.server_token_file).expanduser()
        try:
            token = path.read_text().strip()
        except (OSError, UnicodeDecodeError) as error:
            raise ReportError(f"The server token could not be read from {path}.") from error
        if not token:
            raise ReportError(f"The server token file is empty: {path}")
        # An error about an invalid header would repeat the token.
        if not token.isascii() or not token.isprintable():
            raise ReportError(f"The server token file must hold only the token: {path}")
        return token

    def discover(self, since: date) -> Discovery:
        found = parse_discovery(self._summary(since))
        # Server labels include machines outside the window. Without them the IDs are shown.
        with contextlib.suppress(ReportError, ValueError):
            machines = json.loads(self._get("/api/v1/machines"))
            found.machine_labels = parse_machine_labels(machines) or found.machine_labels
        return found

    def days(self, agent: str, since: date) -> dict[str, DayUsage]:
        return parse_days(self._summary(since, agent=agent))

    def _summary(self, since: date, **extra: str) -> bytes:
        query = {
            "from": since.isoformat(),
            "no_default_range": "true",
            "timezone": self.timezone,
            "breakdowns": "true",
            "include_automated": "true" if self.config.include_automated else "false",
            **extra,
        }
        return self._get("/api/v1/usage/summary?" + urllib.parse.urlencode(query))

    def _get(self, path: str) -> bytes:
        request = urllib.request.Request(self.config.server + path)
        if self.token:
            # Unredirected, so that another host is never sent the token.
            request.add_unredirected_header("Authorization", f"Bearer {self.token}")
        host = urllib.parse.urlsplit(self.config.server).hostname or ""
        # A proxy cannot reach this computer's own server, and would see the token.
        proxies = [urllib.request.ProxyHandler({})] if is_loopback(host) else []
        try:
            opener = urllib.request.build_opener(*proxies)
            with opener.open(request, timeout=SERVER_TIME_LIMIT) as response:
                data = read_answer(response)
        except urllib.error.HTTPError as error:
            reason = None
            # The status is still worth showing when its explanation is cut off.
            with contextlib.suppress(OSError, http.client.HTTPException, ReportError):
                reason = json_error_reason(read_answer(error))
            detail = f": {reason}" if reason else "."
            raise ReportError(f"The server returned HTTP {error.code}{detail}") from error
        except (OSError, ValueError) as error:
            cause = getattr(error, "reason", error)
            reason = getattr(cause, "strerror", None) or cause
            raise ReportError(f"The AgentsView server can't be reached: {reason}") from error
        except http.client.HTTPException as error:
            raise ReportError(f"Reading from the AgentsView server failed: {error}") from error
        # Every route used here answers with an object. A login or proxy page does not.
        if not data.lstrip().startswith(b"{"):
            raise ReportError("The server address doesn't seem to be an AgentsView server.")
        return data


def read_answer(response: Any) -> bytes:
    deadline = time.monotonic() + SERVER_ANSWER_TIME_LIMIT
    data = bytearray()
    while chunk := response.read1(65536):
        data += chunk
        if len(data) > SERVER_ANSWER_SIZE_LIMIT:
            raise ReportError("The server's answer is too large.")
        if time.monotonic() > deadline:
            raise ReportError("The server did not finish its answer within 10 minutes.")
    # Unlike read(), read1() does not report an answer that was cut off.
    if missing := getattr(response, "length", None):
        raise http.client.IncompleteRead(bytes(data), missing)
    return bytes(data)


def is_loopback(host: str) -> bool:
    if host.lower() == "localhost":
        return True
    try:
        return ip_address(host).is_loopback
    except ValueError:
        return False


# --- Stored spend ----------------------------------------------------------------------------


@dataclass
class Sample:
    """What each agent had spent today, by agent, at one moment."""

    at: float
    agents: dict[str, DayUsage]


@dataclass
class State:
    source: dict[str, Any]
    days: dict[str, dict[str, DayUsage]] = field(default_factory=dict)
    samples: list[Sample] = field(default_factory=list)
    machine_labels: dict[str, str] = field(default_factory=dict)
    updated_at: float | None = None
    """The day of the last complete year import."""
    year_day: str | None = None

    @classmethod
    def load(cls, path: Path, source: dict[str, Any]) -> State:
        """What is stored for `source`, or an empty state for any other or unreadable one."""
        try:
            raw = json.loads(path.read_text())
            if raw["version"] != STATE_VERSION or raw["source"] != source:
                return cls(source)
            return cls(
                source=source,
                days={
                    agent: {day: DayUsage(**usage) for day, usage in days.items()}
                    for agent, days in raw["days"].items()
                },
                samples=[
                    Sample(at, {agent: DayUsage(**usage) for agent, usage in agents.items()})
                    for at, agents in raw["samples"]
                ],
                machine_labels=raw["machineLabels"],
                updated_at=raw["updatedAt"],
                year_day=raw["yearDay"],
            )
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            return cls(source)

    def save(self, path: Path) -> None:
        def plain(usages: dict[str, DayUsage]) -> dict[str, Any]:
            return {key: vars(usage) for key, usage in usages.items()}

        text = json.dumps(
            {
                "version": STATE_VERSION,
                "source": self.source,
                "days": {agent: plain(days) for agent, days in self.days.items()},
                "samples": [[sample.at, plain(sample.agents)] for sample in self.samples],
                "machineLabels": self.machine_labels,
                "updatedAt": self.updated_at,
                "yearDay": self.year_day,
            },
            separators=(",", ":"),
        )
        temporary = path.with_suffix(".tmp")
        temporary.write_text(text)
        temporary.replace(path)


def state_folder() -> Path:
    base = os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state"
    return Path(base) / "vibepulse"


def refresh(state: State, source: Any, clock: Clock, *, year: bool) -> list[str]:
    """Brings `state` up to date and returns what failed. One agent cannot fail another."""
    since = clock.year_start if year else clock.recent_start
    found = source.discover(since)
    if found.machine_labels:
        # The command names only the machines in the window, and the year view shows older ones.
        known = {} if state.source["server"] else state.machine_labels
        state.machine_labels = known | found.machine_labels

    today = clock.today.isoformat()
    oldest = clock.year_start.isoformat()
    midnight = clock.start_of(clock.today)
    state.samples = [sample for sample in state.samples if midnight <= sample.at <= clock.now]

    def fetch(agent: str) -> dict[str, DayUsage] | ReportError:
        try:
            return source.days(agent, since)
        except ReportError as error:
            return error

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = dict(zip(found.agents, pool.map(fetch, found.agents), strict=True))
    # An agent that is no longer discovered has no usage in the window.
    for agent in state.days:
        results.setdefault(agent, {})

    errors = []
    spent_today: dict[str, DayUsage] = {}
    for agent, result in sorted(results.items()):
        if isinstance(result, ReportError):
            errors.append(f"{agent_name(agent)}: {result}")
            # The line for this agent stays level until it can be read again.
            if state.samples and agent in state.samples[-1].agents:
                spent_today[agent] = state.samples[-1].agents[agent]
            continue
        kept = {
            day: usage
            for day, usage in state.days.get(agent, {}).items()
            if oldest <= day < since.isoformat()
        }
        state.days[agent] = kept | {
            day: usage for day, usage in result.items() if since.isoformat() <= day <= today
        }
        if not state.days[agent]:
            del state.days[agent]
        if today in result:
            spent_today[agent] = result[today]
        else:
            # Its earlier samples would still count toward a model or machine it shares.
            for sample in state.samples:
                sample.agents.pop(agent, None)
    if spent_today or state.samples:
        state.samples.append(Sample(clock.now, spent_today))
    if not errors:
        state.updated_at = clock.now
        if year:
            state.year_day = today
    return errors


# --- Drawing data ----------------------------------------------------------------------------

AGENT_NAMES = {
    "antigravity": "Antigravity",
    "antigravity-cli": "Antigravity CLI",
    "claude": "Claude Code",
    "codex": "Codex",
    "pi": "Pi",
    "omp": "OhMyPi",
    "gemini": "Gemini",
    "opencode": "OpenCode",
    "copilot": "GitHub Copilot",
}


def agent_name(agent: str) -> str:
    """Any agent can appear. Unknown ones get a name made from their identifier."""
    if agent in AGENT_NAMES:
        return AGENT_NAMES[agent]
    words = agent.replace("_", "-").split("-")
    return " ".join(word[:1].upper() + word[1:] for word in words if word)


# Matplotlib's tab10, tab20, and tab20b with tab20c, without their grays. The macOS app uses the
# same colors: Sources/VibePulse/Utils/UsageSeriesPalette.swift.
TAB10 = "1F77B4 FF7F0E 2CA02C D62728 9467BD 8C564B E377C2 BCBD22 17BECF".split()
TAB20 = (
    "1F77B4 AEC7E8 FF7F0E FFBB78 2CA02C 98DF8A D62728 FF9896 9467BD C5B0D5 8C564B C49C94 "
    "E377C2 F7B6D2 BCBD22 DBDB8D 17BECF 9EDAE5"
).split()
TAB20B_AND_TAB20C = (
    "393B79 5254A3 6B6ECF 9C9EDE 637939 8CA252 B5CF6B CEDB9C 8C6D31 BD9E39 E7BA52 E7CB94 "
    "843C39 AD494A D6616B E7969C 7B4173 A55194 CE6DBD DE9ED6 3182BD 6BAED6 9ECAE1 C6DBEF "
    "E6550D FD8D3C FDAE6B FDD0A2 31A354 74C476 A1D99B C7E9C0 756BB1 9E9AC8 BCBDDC DADAEB"
).split()


def series_colors(names: list[str]) -> dict[str, str]:
    palettes = (TAB10, TAB20, TAB20B_AND_TAB20C)
    colors = next((p for p in palettes if len(names) <= len(p)), palettes[-1])
    return {name: "#" + colors[index % len(colors)] for index, name in enumerate(names)}


def grouped_costs(usages: dict[str, DayUsage], group: str) -> dict[str, float]:
    """What `usages`, keyed by agent, add up to for each agent, model, or machine."""
    costs: dict[str, float] = {}
    for agent, usage in usages.items():
        parts = {"agent": {agent: usage.cost}, "model": usage.models, "machine": usage.machines}
        for name, cost in parts[group].items():
            costs[name] = costs.get(name, 0) + cost
    return costs


def add_costs(total: dict[str, float], costs: dict[str, float]) -> None:
    for name, cost in costs.items():
        total[name] = total.get(name, 0) + cost


def sum_costs(rows: Iterable[dict[str, float]]) -> dict[str, float]:
    total: dict[str, float] = {}
    for row in rows:
        add_costs(total, row)
    return total


@dataclass
class Chart:
    """One view of one grouping. `rows` has the cost of each series at each of `times`."""

    kind: str
    times: list[float]
    start: float
    end: float
    rows: list[dict[str, float]]
    totals: dict[str, float]


def group_charts(
    state: State, hidden: frozenset[str], clock: Clock, group: str
) -> dict[str, Chart]:
    today = clock.today
    tomorrow = clock.start_of(today + timedelta(days=1))
    midnight = clock.start_of(today)

    costs_on: dict[str, dict[str, float]] = {}
    for agent, days in state.days.items():
        if agent not in hidden:
            for day, usage in days.items():
                add_costs(costs_on.setdefault(day, {}), grouped_costs({agent: usage}, group))

    samples = [sample for sample in state.samples if midnight <= sample.at <= clock.now]
    sampled = [
        grouped_costs({a: u for a, u in sample.agents.items() if a not in hidden}, group)
        for sample in samples
    ]

    days = [today - timedelta(days=29 - index) for index in range(30)]
    by_day = [costs_on.get(day.isoformat(), {}) for day in days]
    day_starts = [clock.start_of(day) for day in days]
    # Running totals, so that the week climbs like today does.
    running = [sum_costs(by_day[23 : 24 + index]) for index in range(7)]

    months = [clock.year_start]
    while len(months) < 12:
        months.append((months[-1] + timedelta(days=31)).replace(day=1))
    by_month = [
        sum_costs(costs for day, costs in costs_on.items() if day[:7] == month.isoformat()[:7])
        for month in months
    ]
    month_starts = [clock.start_of(month) for month in months]
    next_month = clock.start_of((months[-1] + timedelta(days=31)).replace(day=1))

    return {
        "today": Chart(
            "line", [sample.at for sample in samples], midnight, tomorrow, sampled, by_day[-1]
        ),
        "week": Chart("line", day_starts[-7:], day_starts[-7], tomorrow, running, running[-1]),
        "month": Chart("bar", day_starts, day_starts[0], tomorrow, by_day, sum_costs(by_day)),
        "year": Chart(
            "bar", month_starts, month_starts[0], next_month, by_month, sum_costs(by_month)
        ),
    }


def draw_charts(charts: dict[str, Chart], label: Callable[[str], str]) -> dict[str, Any]:
    """Names, colors, and orders the series of one grouping."""

    def ordered(rows: Iterable[dict[str, float]]) -> list[str]:
        names = {n for row in rows for n, cost in row.items() if cost > MINIMUM_VISIBLE_COST}
        return sorted(names, key=lambda name: (label(name).lower(), name))

    # Recent series take their colors first, so a series has the same color in every view.
    names = [name for view in ("month", "today", "year") for name in ordered(charts[view].rows)]
    colors = series_colors(list(dict.fromkeys(names)))
    return {
        view: {
            "kind": chart.kind,
            "times": chart.times,
            "start": chart.start,
            "end": chart.end,
            "total": sum(chart.totals.values()),
            "series": [
                {
                    "name": label(name),
                    "color": color,
                    "total": chart.totals[name],
                    "values": [row.get(name, 0) for row in chart.rows],
                }
                for name, color in colors.items()
                if chart.totals.get(name, 0) > MINIMUM_VISIBLE_COST
            ],
        }
        for view, chart in charts.items()
    }


def build_report(
    state: State, config: Config, clock: Clock, errors: Iterable[str]
) -> dict[str, Any]:
    """Everything the panel draws, for each grouping and view."""
    labels: dict[str, Callable[[str], str]] = {
        "agent": agent_name,
        "model": str,
        "machine": lambda machine: state.machine_labels.get(machine) or machine or "No machine",
    }
    views = {
        group: draw_charts(group_charts(state, config.hidden_agents, clock, group), label)
        for group, label in labels.items()
    }
    today = clock.today.isoformat()
    return {
        "day": today,
        "timezone": clock.timezone,
        "todayTotal": views["agent"]["today"]["total"],
        "updatedAt": state.updated_at,
        "yearReady": state.year_day == today,
        "agents": [
            {"id": agent, "name": agent_name(agent), "hidden": agent in config.hidden_agents}
            for agent in sorted(state.days, key=lambda agent: agent_name(agent).lower())
        ],
        "errors": list(errors),
        "views": views,
    }


def usage_report(
    config: Config,
    clock: Clock,
    folder: Path,
    *,
    year: bool = False,
    cached: bool = False,
    make_source: Callable[[Config, str], Any] | None = None,
) -> dict[str, Any]:
    """Refreshes the stored usage unless `cached`, and returns what the panel draws."""
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / "usage.json"
    # A different source or timezone counts days differently, so nothing stored for it is kept.
    identity = {
        "server": config.server,
        "agentsviewPath": config.agentsview_path,
        "includeAutomated": config.include_automated,
        "timezone": clock.timezone,
    }
    if cached:
        return build_report(State.load(path, identity), config, clock, [])
    with open(folder / "lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = State.load(path, identity)
        try:
            make = make_source or (ServerSource if config.server else CommandSource)
            errors = refresh(state, make(config, clock.timezone), clock, year=year)
        except ReportError as error:
            errors = [str(error)]
        else:
            state.save(path)
        return build_report(state, config, clock, errors)


# --- Subscription limits ---------------------------------------------------------------------

LIMIT_COMMANDS = {"claude": "claude", "codex": "codex", "antigravity": "agy"}

HOUR = 3600.0
DAY = 24 * HOUR
# Early in a window, a few minutes of work would project to running out almost at once.
MINIMUM_ELAPSED_FRACTION = 0.03


def window_name(scope: str | None, duration: float | None) -> str:
    """`scope` names the models a limit covers when it does not cover all of them."""
    length = None
    if duration is not None and 60 <= duration < 1000 * DAY:
        minutes = round(duration / 60)
        if minutes == 7 * 24 * 60:
            length = "Weekly"
        elif minutes % (24 * 60) == 0:
            length = f"{minutes // (24 * 60)}-day"
        elif minutes % 60 == 0:
            length = f"{minutes // 60}-hour"
        else:
            length = f"{minutes}-minute"
    if scope:
        return f"{scope} {length.lower()}" if length else scope
    return length or "Limit"


def limit_window(
    *,
    scope: str | None,
    used: float,
    duration: float | None,
    resets_at: float | None,
    as_of: float,
) -> dict[str, Any]:
    """One limit, with where an even pace would be and when it runs out at its average speed.

    Speed is measured at the reading. The panel compares `runsOutAt` and `resetsAt` with the time
    it is drawn.
    """
    pace_left = runs_out_at = None
    lasts = False
    if duration and duration > 0 and resets_at is not None:
        remaining = resets_at - as_of
        elapsed = duration - remaining
        if remaining >= 0 and elapsed >= duration * MINIMUM_ELAPSED_FRACTION:
            pace_left = remaining / duration * 100
            projected = as_of + elapsed * (100 - used) / used if used > 0 else math.inf
            if used < 100:
                lasts = projected >= resets_at
                runs_out_at = None if lasts else projected
    return {
        "name": window_name(scope, duration),
        "left": min(max(100 - used, 0), 100),
        "resetsAt": resets_at,
        "paceLeft": pace_left,
        "runsOutAt": runs_out_at,
        "lasts": lasts,
    }


def iso_timestamp(value: Any) -> float | None:
    if not isinstance(value, str):
        return None
    try:
        parsed = datetime.fromisoformat(value)
    except ValueError:
        return None
    return parsed.timestamp() if parsed.tzinfo else None


def unreadable(provider: str) -> ReportError:
    command = LIMIT_COMMANDS[provider]
    return ReportError(
        f"This version of {command} reports limits in a format VibePulse can't read."
    )


def reading(windows: list[dict[str, Any]], as_of: float) -> dict[str, Any]:
    if not windows:
        raise NoLimits("No subscription limits. Check that you are signed in with a subscription.")
    return {"asOf": as_of, "windows": windows}


def exit_error(result: subprocess.CompletedProcess[bytes]) -> ReportError:
    """Why a tool exited with an error."""
    reason = failure_reason(result)
    # Antigravity gives no error code.
    return SignedOut(reason) if "sign in" in reason.lower() else ReportError(reason)


def check_claude_answer(result: subprocess.CompletedProcess[bytes]) -> None:
    """Confirms that `/usage` was answered without a model turn."""
    try:
        answer = json.loads(result.stdout)
    except ValueError:
        answer = None
    # With verbose output on, the answer is a list and only the result has a turn count.
    messages = answer if isinstance(answer, list) else [answer]
    turns = [
        message["num_turns"]
        for message in messages
        if isinstance(message, dict) and isinstance(message.get("num_turns"), int)
    ]
    # Checked first, because a turn that failed was still used.
    if turns and max(turns) > 0:
        raise UsedTheModel(
            "Paused, because this version of claude uses some of the limit to check it. Update it, "
            'then remove claude from "limits" and add it back, or restart the shell.'
        )
    if result.returncode != 0:
        raise exit_error(result)
    if not turns:
        raise unreadable("claude")


def parse_claude_config(data: bytes | str) -> dict[str, Any]:
    """Reads the limits Claude Code saved.

    Its printed answer is prose, and repeats old numbers without saying so when offline. The
    saved copy has the time it was fetched and the account it belongs to.
    """
    try:
        config = json.loads(data)
        cache = config.get("cachedUsageUtilization")
        account = (config.get("oauthAccount") or {}).get("accountUuid")
        # Numbers saved for another account do not describe this one.
        if not cache or not account or cache.get("accountUuid") != account:
            return reading([], 0)
        as_of = float(cache["fetchedAtMs"]) / 1000
        windows = []
        for limit in cache["utilization"]["limits"]:
            kind = limit["kind"]
            duration = 7 * DAY if kind.startswith("weekly") else None
            if kind == "session":
                duration = 5 * HOUR
            precise = limit.get("percent_precise")
            used = parse_number(limit["percent"] if precise is None else precise)
            if used is None:
                raise TypeError("percent")
            model = (limit.get("scope") or {}).get("model") or {}
            windows.append(
                limit_window(
                    scope=model.get("display_name"),
                    used=used,
                    duration=duration,
                    resets_at=iso_timestamp(limit.get("resets_at")),
                    as_of=as_of,
                )
            )
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        raise unreadable("claude") from error
    return reading(windows, as_of)


# Reading the limits starts no thread or turn: https://learn.chatgpt.com/docs/app-server
CODEX_REQUEST = b"""\
{"id":1,"method":"initialize","params":{"clientInfo":{"name":"vibepulse","version":"1"}}}
{"method":"initialized"}
{"id":2,"method":"account/rateLimits/read"}
"""


# Codex refuses the request with this code when no ChatGPT account is signed in.
CODEX_INVALID_REQUEST = -32600


def codex_answer(output: bytes) -> dict[str, Any] | None:
    """The message that answers the limits request, among notifications and partial lines."""
    for line in output.split(b"\n"):
        with contextlib.suppress(ValueError):
            message = json.loads(line)
            if isinstance(message, dict) and message.get("id") == 2:
                return message
    return None


def parse_codex(answer: dict[str, Any], now: float) -> dict[str, Any]:
    main = "codex"
    try:
        if error := answer.get("error"):
            signed_out = error.get("code") == CODEX_INVALID_REQUEST
            raise (SignedOut if signed_out else ReportError)(str(error["message"]))
        result = answer.get("result") or {}
        snapshots = result.get("rateLimitsByLimitId") or {}
        if not snapshots and result.get("rateLimits"):
            snapshots = {main: result["rateLimits"]}
        windows = []
        for limit_id in sorted(snapshots, key=lambda limit_id: (limit_id != main, limit_id)):
            snapshot = snapshots[limit_id]
            for window in filter(None, (snapshot.get("primary"), snapshot.get("secondary"))):
                used = parse_number(window["usedPercent"])
                if used is None:
                    raise TypeError("usedPercent")
                minutes = parse_number(window.get("windowDurationMins"))
                windows.append(
                    limit_window(
                        scope=None if limit_id == main else snapshot.get("limitName") or limit_id,
                        used=used,
                        duration=None if minutes is None else minutes * 60,
                        resets_at=parse_number(window.get("resetsAt")),
                        as_of=now,
                    )
                )
    except (KeyError, TypeError, AttributeError) as error:
        raise unreadable("codex") from error
    return reading(windows, now)


def parse_antigravity(data: bytes | str, now: float) -> dict[str, Any]:
    try:
        answer = json.loads(data)
        rows = [row.split("\t") for row in (answer.get("response") or "").split("\n")]
        windows = []
        for group in answer["command"]["data"].get("groups") or []:
            scope = group["name"]
            for bucket in group.get("buckets") or []:
                fraction = parse_number(bucket.get("remaining_fraction"))
                left = None if fraction is None else fraction * 100
                if left is None:
                    # The JSON leaves out a fraction of zero, so an exhausted limit has only its
                    # text row: group, bucket, percent left, reset time.
                    printed = next(
                        (r[2] for r in rows if len(r) > 2 and r[:2] == [scope, bucket.get("name")]),
                        "",
                    )
                    left = parse_number(printed[:-1]) if printed.endswith("%") else None
                if left is None:
                    continue
                length = bucket.get("window") or ""
                hours = parse_number(length[:-1]) if length.endswith("h") else None
                duration = 7 * DAY if length == "weekly" else hours and hours * HOUR
                named = scope[: -len(" models")] if scope.lower().endswith(" models") else scope
                windows.append(
                    limit_window(
                        scope=named,
                        used=100 - left,
                        duration=duration,
                        resets_at=iso_timestamp(bucket.get("reset_time")),
                        as_of=now,
                    )
                )
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        raise unreadable("antigravity") from error
    return reading(windows, now)


def read_limits(provider: str) -> dict[str, Any]:
    """Asks the provider's own tool, which uses its own login. No credential is read here."""
    command = LIMIT_COMMANDS[provider]
    executable = find_executable(command)
    if not executable:
        raise ReportError(f"{command} not found.")
    try:
        if provider == "claude":
            # Safe mode skips the user's hooks and plugins. Without a saved session, agentsview
            # has nothing to count.
            result = run_tool(
                [executable, "-p", "/usage", "--output-format", "json", "--safe-mode",
                 "--no-session-persistence"],
                time_limit=LIMIT_TIME_LIMIT,
            )  # fmt: skip
            check_claude_answer(result)
            folder = os.environ.get("CLAUDE_CONFIG_DIR") or Path.home()
            return parse_claude_config((Path(folder) / ".claude.json").read_bytes())
        if provider == "codex":
            result = run_tool(
                [executable, "app-server"],
                time_limit=LIMIT_TIME_LIMIT,
                request=CODEX_REQUEST,
                is_answered=lambda output: codex_answer(output) is not None,
            )
            # Codex can answer and still exit with an error when its input closes.
            answer = codex_answer(result.stdout)
            if answer is not None:
                return parse_codex(answer, time.time())
            raise unreadable("codex") if result.returncode == 0 else exit_error(result)
        result = run_tool([executable, "usage", "--json"], time_limit=LIMIT_TIME_LIMIT)
        if result.returncode != 0:
            raise exit_error(result)
        return parse_antigravity(result.stdout, time.time())
    except subprocess.TimeoutExpired as error:
        raise ReportError("No answer within a minute.") from error
    except OSError as error:
        raise ReportError(f"{command}: {error.strerror}.") from error


# --- Command line ----------------------------------------------------------------------------


def main(arguments: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n", 1)[0])
    commands = parser.add_subparsers(dest="command", required=True)
    usage = commands.add_parser("usage", help="refresh and print agent spend")
    usage.add_argument("--year", action="store_true", help="import the last 12 calendar months")
    usage.add_argument("--cached", action="store_true", help="print stored spend, fetch nothing")
    usage.add_argument("--config", default="{}", metavar="JSON", help="the widget's settings")
    limits = commands.add_parser("limits", help="print what is left of a subscription")
    limits.add_argument("provider", choices=LIMIT_COMMANDS)
    options = parser.parse_args(arguments)
    signal.signal(signal.SIGTERM, _stop)

    try:
        if options.command == "limits":
            report = read_limits(options.provider)
        else:
            report = usage_report(
                Config.parse(options.config),
                Clock(time.time(), system_timezone()),
                state_folder(),
                year=options.year,
                cached=options.cached,
            )
    except (ReportError, OSError) as error:
        report = {"error": {"kind": getattr(error, "kind", "failed"), "message": str(error)}}
    json.dump(report, sys.stdout)
    print()
    return 1 if "error" in report else 0


if __name__ == "__main__":
    sys.exit(main())
