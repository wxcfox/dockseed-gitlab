#!/usr/bin/env python3
"""Countersign: high-risk GitLab actions run only once enough people have signed.

Runs as the countersign Compose service; see docs/countersign.md. The rules file
(COUNTERSIGN_RULES_FILE, TOML) says which merge requests each rule governs, whose
Approve counts and how many are needed from each roster, and what to do once the
signatures are there. Two actions:

- delete. GitLab's bundled Nginx (ops/countersign/gitlab.rb.example) sends requests
  that could delete a project or group to port 8931; everything else never arrives.
  A deletion becomes a merge request in COUNTERSIGN_REQUESTS_PROJECT, created by
  the service account whose token this program holds. Once every roster of the
  delete rule has its votes (the initiator counts if a roster names them), the
  program deletes the target through the GitLab API, so it goes to the recycle bin.
  Every other request is forwarded to GitLab unchanged through the internal port
  8932, which only accepts requests carrying the upstream key.
- merge. Merge requests into a controlled branch of a project under a controlled
  group merge only through this program, once every roster of every rule covering
  them signed the current head. At start the program writes the controlled branches
  for the pre-receive hook (ops/countersign/pre-receive) that refuses every other
  update of them.

A roster names GitLab users, or "@admin" (current administrators) or "@maintainer"
(Maintainers and Owners of the merge request's project). The rules are read once,
at start; a file that cannot be used, or no rule at all, refuses to start. A system
hook on port 8933 reports merge request events; the program never trusts their
content and recounts through the API. Two things must not go wrong, and the code is
built around them: nothing merges or is deleted without the votes, and nobody but
the service account writes a controlled branch. Everything else may fail and is
fixed by doing it again (Approve again, edit the request, restart the service).
Standard library only; tomllib needs Python 3.11+.
"""
import datetime
import html
import http.client
import json
import os
import queue
import re
import signal
import sys
import threading
import time
import tomllib
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LISTEN_PORT = 8931
HOOK_PORT = 8933
DEFAULT_UPSTREAM = "http://gitlab:8932"
DEFAULT_RULES_FILE = "/run/secrets/countersign/rules.toml"
DEFAULT_STATE_FILE = "/run/countersign/controlled"  # read by ops/countersign/pre-receive inside the GitLab container
DEFAULT_TOKEN_FILE = "/run/secrets/countersign/token"
DEFAULT_KEY_FILE = "/run/secrets/countersign/upstream-key"
KEY_HEADER = "X-Countersign-Key"
CHECK_PATH = "/.countersign"
# Settings forms (with avatars) are far smaller. Larger form bodies that could
# carry _method are refused instead of being forwarded uninspected.
MAX_INSPECTED_BODY = 8 * 1024 * 1024
MAX_PART_HEADER = 16 * 1024
MAX_HOOK_BODY = 1024 * 1024
MAX_QUEUED_HOOKS = 2000
UPSTREAM_TIMEOUT = 900
API_TIMEOUT = 60
CHUNK = 64 * 1024
HOP_BY_HOP = frozenset({
    "connection", "keep-alive", "proxy-connection", "proxy-authenticate",
    "proxy-authorization", "te", "trailer", "trailers", "transfer-encoding", "upgrade",
})
PROJECT_PATH = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_.][A-Za-z0-9_.-]*)+")
GROUP_PATH = re.compile(r"[A-Za-z0-9_.][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_.][A-Za-z0-9_.-]*)*")
USERNAME = re.compile(r"[A-Za-z0-9_.][A-Za-z0-9_.-]*")
BRANCH_NAME = re.compile(r"[^\s*?\[\\~^:]+")  # an exact branch name, never a wildcard
UPSTREAM_KEY = re.compile(r"[A-Za-z0-9]{32,128}")
# delete/<kind>-<target id>/u-<initiator id>-<milliseconds>; a source branch cannot be renamed.
BRANCH = re.compile(r"delete/(project|group)-([0-9]+)/u-([0-9]+)-[0-9]+")
# Project imports that may overwrite (and so destroy) an existing project.
IMPORT_ENDPOINTS = frozenset({"import", "remote-import", "remote-import-s3"})
NOUNS = {"project": "工程", "group": "组"}
# Who a roster may name besides usernames, per action.
WILDCARDS = {"delete": ("@admin",), "merge": ("@maintainer",)}
# Rack: %r|\Amultipart/.*boundary=\"?([^\";,]+)\"?|ni. The lookahead yields every
# boundary= occurrence, including the last one that Rack's greedy match picks.
BOUNDARY = re.compile(r'(?=boundary="?([^";,]+)"?)', re.I)
FALSE_VALUES = frozenset({"", "0", "false", "f", "no", "n", "off"})
CONTROL = re.compile(r"[\x00-\x1f\x7f]")  # a secrets file holds one line and nothing else
TIMESTAMP = re.compile(r"(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d):(\d\d)(?:\.(\d{1,6})\d*)?(Z|[+-]\d\d:?\d\d)?")
RECORD_LEAD = "签字已齐，尝试合并。\n\n"
TABLE_HEAD = "| 名册 | 签字人 | 签字时间 |\n| --- | --- | --- |"
# The status note on a controlled merge request: who still has to sign. Posted once, then
# edited; the marker is an HTML comment, which GitLab does not render.
STATUS_MARK = "<!-- countersign:status -->\n"
STATUS_HEAD = "| 名册 | 可签字的人 | 需要 | 已签 |\n| --- | --- | --- | --- |"
MAX_LISTED = 8  # rosters with more people are summarized, not listed
# Labels on deletion requests, created in the requests project when missing: fixed colors.
LABELS = {"已删除": "#6e49cb", "已拒绝": "#8f8f8f"}
DONE_MARK = "已进入回收站，保留期内管理员可以在回收站恢复"


def grape_literal(text):
    """How GitLab's API router (Grape over Mustermann) matches a route literal: every
    character may also arrive percent-encoded. So a "/" in the route also matches
    %2F, while an :id is one raw segment that may carry %2F to mean a slash."""
    return "".join(f"(?:{re.escape(char)}|%{ord(char):02x})" for char in text)


API_ROUTE = re.compile(grape_literal("/api/v4/") + "(?P<endpoint>" + grape_literal("projects") + "|" + grape_literal("groups") + ")"
                       + grape_literal("/") + r"(?P<id>[^/]+)", re.I)


class GitLabError(Exception):
    """GitLab could not be asked; nothing is executed or forwarded."""


class ConfigError(GitLabError):
    """Something in the configuration is wrong: the service refuses to start on it, and
    nothing is executed or forwarded when it turns up later."""


class Unsettled(GitLabError):
    """GitLab has not finished writing what an event announced; the next event recounts."""


class Config:
    def __init__(self, requests_project, rules_file, state_file, token_file, key_file, upstream):
        self.requests_project = requests_project
        self.rules_file = rules_file
        self.state_file = state_file
        self.token_file = token_file
        self.key_file = key_file
        self.upstream = upstream


def load_config(env):
    project = env.get("COUNTERSIGN_REQUESTS_PROJECT", "").strip().strip("/")
    if project and not PROJECT_PATH.fullmatch(project):
        raise ConfigError("COUNTERSIGN_REQUESTS_PROJECT must be a full project path such as countersign-bot/requests")
    upstream = urllib.parse.urlsplit(env.get("COUNTERSIGN_GITLAB_URL", "").strip() or DEFAULT_UPSTREAM)
    if upstream.scheme != "http" or not upstream.hostname or upstream.path not in ("", "/"):
        raise ConfigError("COUNTERSIGN_GITLAB_URL must be http://host[:port]")
    return Config(project, env.get("COUNTERSIGN_RULES_FILE", "").strip() or DEFAULT_RULES_FILE,
                  env.get("COUNTERSIGN_STATE_FILE", "").strip() or DEFAULT_STATE_FILE,
                  env.get("COUNTERSIGN_TOKEN_FILE", "").strip() or DEFAULT_TOKEN_FILE,
                  env.get("COUNTERSIGN_UPSTREAM_KEY_FILE", "").strip() or DEFAULT_KEY_FILE,
                  (upstream.hostname, upstream.port or 80))


def log(message):
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    sys.stderr.write(f"{stamp} countersign: {message}\n")
    sys.stderr.flush()


def printable(value, limit=512):
    return re.sub(r"[^\x21-\x7e]", "?", str(value) if value is not None else "-")[:limit]


def flat(text):
    """One line of text. Names and titles go into notes written by the service
    account, where a line starting with a slash would run as a quick action."""
    return re.sub(r"\s+", " ", str(text if text is not None else "")).strip()


def cell(text):
    """One table cell: a pipe would end the cell."""
    return flat(text).replace("|", "\\|")


def signer(user):
    return f"{flat(user.get('name')) or flat(user['username'])} @{flat(user['username'])}"


def display_time(value):
    """A GitLab timestamp as "YYYY-MM-DD HH:MM:SS +HH:MM", in the offset GitLab gave it."""
    when = parse_time(value)
    if when is None:
        return flat(value)
    offset = when.utcoffset() or datetime.timedelta(0)
    minutes = abs(int(offset.total_seconds())) // 60
    return f"{when:%Y-%m-%d %H:%M:%S} {'-' if offset < datetime.timedelta(0) else '+'}{minutes // 60:02d}:{minutes % 60:02d}"


def read_secret(path, name):
    """One line of text from a secrets file. The file's content never appears in an error."""
    try:
        with open(path, encoding="utf-8") as handle:
            value = handle.read().strip()
    except (OSError, UnicodeDecodeError) as error:
        raise GitLabError(f"cannot read the {name} file ({getattr(error, 'strerror', None) or 'not UTF-8'})") from None
    if not value:
        raise GitLabError(f"the {name} file is empty")
    if CONTROL.search(value):
        raise ConfigError(f"the {name} file must hold one line")
    return value


def parse_time(value):
    """A GitLab timestamp as an aware datetime, or None when it cannot be read."""
    match = TIMESTAMP.fullmatch(str(value or "").strip())
    if not match:
        return None
    year, month, day, hour, minute, second, fraction, zone = match.groups()
    offset = datetime.timedelta(0)
    if zone and zone != "Z":
        digits = zone[1:].replace(":", "")
        offset = (-1 if zone[0] == "-" else 1) * datetime.timedelta(hours=int(digits[:2]), minutes=int(digits[2:]))
    try:
        return datetime.datetime(int(year), int(month), int(day), int(hour), int(minute), int(second),
                                 int((fraction or "0").ljust(6, "0")), tzinfo=datetime.timezone(offset))
    except ValueError:
        return None


# Rules ---------------------------------------------------------------------
class Roster:
    """Who may sign for one group of seats, and how many of them must."""

    def __init__(self, name, votes, members):
        self.name = name
        self.votes = votes
        self.wildcards = [member for member in members if member.startswith("@")]
        self.usernames = [member for member in members if not member.startswith("@")]
        self.ids = {}  # user id -> username, as GitLab resolved the usernames when the file was loaded

    def describe(self):
        parts = self.wildcards + ([f"{len(self.ids)} users"] if self.usernames else [])
        return f"{flat(self.name)} needs {self.votes} of {' + '.join(parts)}"


class Rule:
    def __init__(self, action, rosters, groups=(), branches=()):
        self.action = action
        self.rosters = rosters
        self.groups = list(groups)      # merge: full paths of the controlled groups
        self.branches = list(branches)  # merge: the controlled branches

    def scopes(self, project):
        """Whether the project lives under one of the controlled groups, at any depth."""
        namespace = (project.get("namespace") or {}).get("full_path") or ""
        return any(namespace == group or namespace.startswith(group + "/") for group in self.groups)

    def covers(self, project, branch):
        """Whether a merge request into branch of project is governed by this rule."""
        return branch in self.branches and self.scopes(project)

    def describe(self):
        scope = f"groups {', '.join(self.groups)}; branches {', '.join(self.branches)}; " if self.action == "merge" else ""
        return f"{self.action}: {scope}rosters {'; '.join(roster.describe() for roster in self.rosters)}"


class Rules:
    def __init__(self, rules):
        self.rules = rules
        deletes = [rule for rule in rules if rule.action == "delete"]
        self.delete = deletes[0] if deletes else None
        self.merges = [rule for rule in rules if rule.action == "merge"]

    def describe(self):
        return ([f"rule {index}: {rule.describe()}" for index, rule in enumerate(self.rules, 1)]
                or ["no rules: deletions are forwarded, merge requests are left alone"])


def expect(condition, message):
    if not condition:
        raise ConfigError(message)


def parse_rules(text):
    """The rules in a TOML document; ConfigError names the first problem. Every field is
    required and nothing is implied, so a file says exactly what it does."""
    try:
        document = tomllib.loads(text)
    except tomllib.TOMLDecodeError as error:
        raise ConfigError(f"not valid TOML: {error}") from None
    expect(set(document) <= {"rule"}, "only [[rule]] tables are allowed at the top level")
    entries = document.get("rule", [])
    expect(isinstance(entries, list), "rule must be an array of tables: write [[rule]]")
    rules = [parse_rule(entry, f"rule {index}") for index, entry in enumerate(entries, 1)]
    expect(sum(rule.action == "delete" for rule in rules) <= 1, "only one delete rule is allowed")
    return Rules(rules)


def parse_rule(entry, where):
    expect(isinstance(entry, dict), f"{where} is not a table")
    action = entry.get("action")
    expect(isinstance(action, str) and action in WILDCARDS, f'{where}: action must be "delete" or "merge"')
    fields = {"action", "rosters"} | ({"groups", "branches"} if action == "merge" else set())
    expect(set(entry) == fields, f"{where} ({action}) needs exactly these fields: {', '.join(sorted(fields))}")
    rosters = entry["rosters"]
    expect(isinstance(rosters, list) and rosters, f"{where}: rosters must be a non-empty array")
    rosters = [parse_roster(roster, f"{where} roster {index}", action) for index, roster in enumerate(rosters, 1)]
    expect(len({roster.name for roster in rosters}) == len(rosters), f"{where}: two rosters have the same name")
    if action == "delete":
        return Rule(action, rosters)
    return Rule(action, rosters, names(entry["groups"], f"{where}: groups", GROUP_PATH, "group paths without a leading slash"),
                names(entry["branches"], f"{where}: branches", BRANCH_NAME, "exact branch names"))


def names(value, where, pattern, what):
    expect(isinstance(value, list) and value and all(isinstance(item, str) and pattern.fullmatch(item) for item in value),
           f"{where} must be a non-empty array of {what}")
    expect(len(set(value)) == len(value), f"{where} repeats an entry")
    return list(value)


def parse_roster(entry, where, action):
    expect(isinstance(entry, dict) and set(entry) == {"name", "votes", "members"}, f"{where} needs exactly name, votes and members")
    name, votes, members = entry["name"], entry["votes"], entry["members"]
    expect(isinstance(name, str) and flat(name), f"{where}: name must be a non-empty string")
    expect(type(votes) is int and votes >= 1, f"{where}: votes must be a positive integer")
    expect(isinstance(members, list) and members and all(isinstance(member, str) for member in members),
           f"{where}: members must be a non-empty array of strings")
    expect(len(set(members)) == len(members), f"{where}: members repeats an entry")
    for member in members:
        if member.startswith("@"):
            expect(member in WILDCARDS[action], f"{where}: {member} is not allowed in a {action} rule (only {', '.join(WILDCARDS[action])})")
        else:
            expect(USERNAME.fullmatch(member), f"{where}: {member!r} is not a GitLab username")
    roster = Roster(flat(name), votes, members)
    expect(roster.wildcards or votes <= len(roster.usernames),
           f"{where}: votes ({votes}) exceed the members listed ({len(roster.usernames)})")
    return roster


def resolve_rules(rules, engine):
    """Check the rules against GitLab: every username is an active human account other
    than the service account, every controlled group exists. Group paths are kept as
    GitLab spells them."""
    service_id = engine.service()["id"]
    for index, rule in enumerate(rules.rules, 1):
        for roster in rule.rosters:
            roster.ids = {}
            for username in roster.usernames:
                where = f"rule {index} roster {flat(roster.name)}: user {username}"
                matches = engine.gitlab.get("users", {"username": username}) or []
                user = next((each for each in matches if isinstance(each, dict)
                             and str(each.get("username", "")).lower() == username.lower()), None)
                expect(user, f"{where} does not exist")
                expect(user.get("state") == "active", f"{where} is {user.get('state')}")
                expect(not user.get("bot"), f"{where} is a bot account")
                expect(user["id"] != service_id, f"{where} is the service account")
                roster.ids[user["id"]] = user["username"]
        for position, path in enumerate(rule.groups):
            group = engine.gitlab.get("groups/" + urllib.parse.quote(path, safe=""), {"with_projects": "false"})
            expect(group and group.get("full_path"), f"rule {index}: group {path} does not exist")
            rule.groups[position] = group["full_path"]


def load_rules(path, engine):
    """The rules file, parsed, checked against GitLab and echoed. Read once, at start:
    to change the rules, change the file and restart the service."""
    try:
        with open(path, "rb") as handle:
            text = handle.read().decode("utf-8")
    except OSError as error:
        raise ConfigError(f"cannot read {path} ({error.strerror})") from None
    except UnicodeDecodeError as error:
        raise ConfigError(f"{path} is not UTF-8 ({error})") from None
    rules = parse_rules(text)
    expect(rules.rules, f"{path} holds no rule; write at least one [[rule]], or do not run the service")
    if rules.delete and not engine.config.requests_project:
        raise ConfigError("a delete rule needs COUNTERSIGN_REQUESTS_PROJECT")
    resolve_rules(rules, engine)
    log(f"rules loaded from {path}")
    for line in rules.describe():
        log(line)
    return rules


# Requests ------------------------------------------------------------------
def request_path(target):
    """Path part of an origin-form or absolute-form request target, without the query."""
    if not target.startswith("/"):
        target = urllib.parse.urlsplit(target).path or "/"
    return target.split("?", 1)[0]


def dot_resolved(segments):
    resolved = []
    for segment in segments:
        if segment in ("", "."):
            continue
        if segment == "..":
            if resolved:
                resolved.pop()
            continue
        resolved.append(segment)
    return resolved


def with_format_variants(ref):
    """Rails routes accept an optional .format suffix of almost any characters;
    try the path cut at every dot of its last segment."""
    head, _, last = ref.rpartition("/")
    variants = [ref]
    position = last.find(".")
    while position > 0:
        variants.append((head + "/" if head else "") + last[:position])
        position = last.find(".", position + 1)
    return list(dict.fromkeys(variants))


def api_route(target):
    """(endpoint, decoded id) when GitLab's API router would read the raw path as
    /api/v4/projects/:id or /api/v4/groups/:id, else None. Repeated slashes and dot
    segments are resolved first, as Nginx does before deciding what to send here;
    over-matching is safe, since a candidate that is not an existing project or
    group is forwarded unchanged."""
    path = "/" + "/".join(dot_resolved(request_path(target).split("/")))
    match = API_ROUTE.fullmatch(path)
    if not match:
        return None
    return urllib.parse.unquote(match.group("endpoint")).lower(), urllib.parse.unquote(match.group("id"), errors="replace")


def deletion_candidates(target):
    """(kind, ref) pairs a DELETE to this path could remove; kind is project,
    group or any, ref a full path or numeric ID. Empty when the path cannot be a
    project or group destroy route."""
    segments = dot_resolved(urllib.parse.unquote(request_path(target), errors="replace").split("/"))
    if segments[:1] and segments[0].lower() == "api":
        # "api" is a reserved top-level name, never a group. GitLab's API router lets
        # %2F stand for a "/" of the route itself (/api/v4%2Fprojects/123 deletes project
        # 123), so the endpoint is read the same way instead of segment by segment.
        route = api_route(target)
        if route is None:
            return []
        endpoint, ref = route
        return [("project" if endpoint == "projects" else "group", variant) for variant in with_format_variants(ref)]
    # Web routes see the fully decoded path.
    if "-" in segments:
        return []
    candidates = web_candidates(segments)
    if len(segments) >= 3 and segments[0].lower() == "o":
        candidates += web_candidates(segments[2:])  # Organization-scoped paths: /o/<organization>/...
    return list(dict.fromkeys(candidates))


def web_candidates(segments):
    head = [segment.lower() for segment in segments[:2]]
    if head == ["admin", "projects"]:
        kind, rest = "project", segments[2:]
    elif head == ["admin", "groups"]:
        kind, rest = "group", segments[2:]
    elif head[:1] == ["groups"]:
        kind, rest = "group", segments[1:]
    else:
        kind, rest = "any", segments
    if not rest or (kind == "project" and len(rest) < 2):
        return []
    if kind == "any" and len(rest) == 1:
        kind = "group"  # A project always has a namespace.
    return [(kind, ref) for ref in with_format_variants("/".join(rest))]


def import_endpoint(target):
    """Whether the path is a project import endpoint, with or without a .format suffix."""
    route = api_route(target)
    return bool(route) and route[0] == "projects" and any(variant.lower() in IMPORT_ENDPOINTS for variant in with_format_variants(route[1]))


def urlencoded_values(body, field):
    values = []
    # Rack 2 also splits on ";" and skips spaces after separators.
    for piece in re.split(r"[&;]", body.decode("latin-1")):
        key, _, value = piece.partition("=")
        if urllib.parse.unquote_plus(key, encoding="latin-1").strip().lower() == field:
            values.append(urllib.parse.unquote_plus(value, encoding="latin-1"))
    return values


def mentions(head, fields):
    """Whether a multipart part header mentions one of the fields anywhere: in
    name=, Content-ID (which Rack also uses as a name) or escaped. Over-matching
    only refuses more."""
    text = head.decode("latin-1").replace("\\", "").lower()
    return any(field in text for field in fields)


def multipart_values(body, boundary, field):
    values = []
    # Parts after the closing delimiter are scanned too: matching more is safe.
    for part in body.split(b"--" + boundary)[1:]:
        head, separator, value = part.partition(b"\r\n\r\n")
        if not separator:
            head, separator, value = part.partition(b"\n\n")
        if separator and mentions(head, (field,)):
            values.append(value.rstrip(b"\r\n").decode("latin-1"))
    return values


def multipart_boundaries(content_type):
    boundaries = set()
    for match in BOUNDARY.finditer(content_type or ""):
        boundaries.update({match.group(1), match.group(1).strip()})
    boundaries.discard("")
    return {boundary.encode("latin-1") for boundary in boundaries}


def field_values(headers, body, field):
    """Values Rack could read for a form field. Parses the body as urlencoded and
    as multipart with every boundary in any Content-Type, whatever the media
    type says: reading more than Rack would only refuses more."""
    values = urlencoded_values(body, field)
    for content_type in content_types(headers):
        for boundary in multipart_boundaries(content_type):
            values.extend(multipart_values(body, boundary, field))
    return values


class MultipartWatch:
    """Streaming check of a large multipart body for parts that mention one of
    the fields. Only part headers are inspected, so file contents never cause a
    refusal."""

    def __init__(self, boundaries, fields=("_method",)):
        self.delimiters = [b"--" + boundary for boundary in boundaries]
        self.fields = fields
        self.carry = max(len(delimiter) for delimiter in self.delimiters) - 1
        self.buffer = b""

    def suspicious(self, chunk):
        """True once the stream mentions a field in a part header, or a header is implausibly long."""
        self.buffer += chunk
        keep = max(0, len(self.buffer) - self.carry)
        for delimiter in self.delimiters:
            position = 0
            while True:
                found = self.buffer.find(delimiter, position)
                if found < 0:
                    break
                start = found + len(delimiter)
                ends = [end for end in (self.buffer.find(b"\r\n\r\n", start), self.buffer.find(b"\n\n", start)) if end >= 0]
                if not ends:
                    if len(self.buffer) - start > MAX_PART_HEADER:
                        return True
                    keep = min(keep, found)  # Header continues in the next chunk.
                    break
                if mentions(self.buffer[start:min(ends)], self.fields):
                    return True
                position = min(ends)
        self.buffer = self.buffer[keep:]
        return False


def content_types(headers):
    values = headers.get_all("Content-Type") or [None]
    if len(values) > 1:
        values.append(", ".join(values))
    return values


def media_types(headers):
    # Rack's media type ends at the first ";" or ",".
    return {re.split(r"[;,]", value or "", 1)[0].strip().lower() for value in content_types(headers)}


def override_header_deletes(headers):
    return any("delete" in value.lower() for value in headers.get_all("X-HTTP-Method-Override") or [])


def requests_delete(method, headers, body):
    if method == "DELETE" or override_header_deletes(headers):
        return True
    return method == "POST" and any(value.strip().lower() == "delete" for value in field_values(headers, body, "_method"))


def import_overwrites(target, headers, body):
    """Whether a project import asks to overwrite (and so destroy) an existing project."""
    query = urllib.parse.parse_qs(urllib.parse.urlsplit(target).query, keep_blank_values=True)
    values = [value for key, items in query.items() if key.lower() == "overwrite" for value in items]
    values += field_values(headers, body, "overwrite")
    try:
        document = json.loads(body) if body.strip()[:1] == b"{" else None
    except ValueError:
        document = None
    if isinstance(document, dict):
        values += [str(value) for key, value in document.items() if key.lower() == "overwrite"]
    return any(str(value).strip().lower() not in FALSE_VALUES for value in values)


class GitLab:
    """Minimal GitLab REST client over the internal port. Secrets are read on
    every call, so a renewed token written into the same file takes effect
    without a restart."""

    def __init__(self, upstream, token_file, key_file):
        self.host, self.port = upstream
        self.token_file = token_file
        self.key_file = key_file

    def token(self):
        return read_secret(self.token_file, "token")

    def key(self):
        key = read_secret(self.key_file, "upstream key")
        if not UPSTREAM_KEY.fullmatch(key):
            raise GitLabError("the upstream key must be 32 to 128 letters or digits")
        return key

    def call(self, method, path, params=None, data=None, credentials=None):
        """(status, decoded JSON or None). credentials replaces the service token."""
        url = (path if path.startswith("/") else f"/api/v4/{path}") + (f"?{urllib.parse.urlencode(params)}" if params else "")
        body = json.dumps(data).encode("utf-8") if data is not None else None
        headers = {"Accept": "application/json", KEY_HEADER: self.key()}
        if body is not None:
            headers["Content-Type"] = "application/json"
        if credentials is None:
            headers["PRIVATE-TOKEN"] = self.token()
        else:
            headers.update(credentials)
        connection = http.client.HTTPConnection(self.host, self.port, timeout=API_TIMEOUT)
        try:
            connection.request(method, url, body=body, headers=headers)
            response = connection.getresponse()
            raw = response.read()
        except (OSError, http.client.HTTPException) as error:
            raise GitLabError(f"GitLab is unreachable ({error})") from None
        finally:
            connection.close()
        try:
            payload = json.loads(raw) if raw else None
        except ValueError:
            payload = None
        if response.status == 401 and credentials is None:
            raise GitLabError("the service token was rejected (expired or revoked?)")
        if response.status == 403 and payload is None and b"upstream key" in raw:
            raise GitLabError("the internal GitLab port refused the upstream key; compare it with gitlab.rb")
        return response.status, payload

    def get(self, path, params=None):
        status, payload = self.call("GET", path, params)
        if status == 404:
            return None
        if status != 200:
            raise GitLabError(f"GET {path} returned {status}")
        return payload

    def pages(self, path, params, limit=20):
        items = []
        for page in range(1, limit + 1):
            batch = self.get(path, dict(params, per_page=100, page=page)) or []
            items.extend(batch)
            if len(batch) < 100:
                break
        return items

    def write(self, method, path, data=None, ok=(200, 201, 202, 204)):
        status, payload = self.call(method, path, data=data)
        if status not in ok:
            message = payload.get("message") if isinstance(payload, dict) else None
            raise GitLabError(f"{method} {path} returned {status}" + (f": {message}" if message else ""))
        return payload


class Credentials:
    """What a request authenticates with, the way GitLab's API reads it."""

    def __init__(self, handler, body):
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(handler.path).query)
        self.tokens = {name: handler.headers[name] for name in ("Private-Token", "Authorization") if handler.headers.get(name)}
        self.params = {name: query[name][0] for name in ("private_token", "access_token") if query.get(name)}
        self.job = bool(handler.headers.get("Job-Token") or query.get("job_token"))
        self.cookie = handler.headers.get("Cookie")
        csrf = handler.headers.get("X-CSRF-Token") or next(iter(field_values(handler.headers, body, "authenticity_token")), None)
        self.csrf = csrf.strip() if csrf else None


class Outcome:
    def __init__(self, kind, status=200, message="", url=None):
        self.kind = kind  # forward, refuse, pending, executed
        self.status = status
        self.message = message
        self.url = url


# Counting ------------------------------------------------------------------
class Count:
    """One roster's signers in a tally."""

    def __init__(self, roster):
        self.roster = roster
        self.name = roster.name
        self.votes = roster.votes
        self.signers = []  # (user, approved_at), approved_at None for the initiator of a deletion

    def complete(self):
        return len(self.signers) >= self.votes


class Tally:
    def __init__(self, head, counts, complete, stale):
        self.head = head          # the sha the signatures refer to
        self.counts = counts
        self.complete = complete  # every roster has its votes
        self.stale = stale        # approvals that predate the current head

    def seats(self):
        return ", ".join(f"{flat(count.name)} {len(count.signers)}/{count.votes}" for count in self.counts)

    def progress(self):
        """(rosters satisfied, rosters)."""
        return sum(count.complete() for count in self.counts), len(self.counts)

    def signer_ids(self):
        return ",".join(str(user["id"]) for count in self.counts for user, _ in count.signers)

    def signatures(self):
        return "；".join(f"{flat(count.name)} " + "、".join(f"@{user['username']}" + ("（发起人）" if when is None else "")
                                                        for user, when in count.signers)
                        for count in self.counts if count.signers)

    def table(self):
        """The signatures as a Markdown table: roster, signer, time (the initiator of a
        deletion signed by asking)."""
        rows = [f"| {cell(count.name)} | {cell(signer(user))} | {cell(display_time(when)) if when is not None else '发起人'} |"
                for count in self.counts for user, when in count.signers]
        return "\n".join([TABLE_HEAD, *rows])

    def lines(self):
        """The signatures as plain text, one line each, for a commit message."""
        return [f"- {flat(count.name)}：{signer(user)}，签字时间 {display_time(when) if when is not None else '发起人'}"
                for count in self.counts for user, when in count.signers]


def seat_voters(memberships, minimums):
    """Give each voter to one roster so that as many seats as possible are filled (a
    maximum bipartite matching): a voter in several rosters goes where needed, and
    is never counted twice. Returns ([roster index per voter], all seats filled)."""
    seats = [roster for roster, minimum in enumerate(minimums) for _ in range(minimum)]
    holder = {}  # seat -> voter

    def seat(voter, tried):
        for index, roster in enumerate(seats):
            if roster in memberships[voter] and index not in tried:
                tried.add(index)
                if index not in holder or seat(holder[index], tried):
                    holder[index] = voter
                    return True
        return False

    for voter in range(len(memberships)):
        seat(voter, set())
    chosen = {voter: seats[index] for index, voter in holder.items()}
    return [chosen.get(voter, min(memberships[voter])) for voter in range(len(memberships))], len(holder) == len(seats)


class Engine:
    """What the rules share: one token, one lock, one view of who is who, one way of
    counting. The lock serializes counting and executing: events are rare, and it keeps
    a request from being created or executed twice."""

    def __init__(self, config, gitlab):
        self.config = config
        self.gitlab = gitlab
        self.lock = threading.Lock()
        self._service = (None, None)
        self.deletions = DeleteRule(self)
        self.merges = MergeRule(self)
        self.rules = load_rules(config.rules_file, self)
        self.publish()

    # Identities ------------------------------------------------------------
    def service(self):
        token = self.gitlab.token()
        if self._service[0] != token:  # A renewed token may belong to another account.
            user = self.gitlab.get("user")
            if not user or not user.get("is_admin"):
                raise GitLabError("the service token must belong to an administrator")
            self._service = (token, user)
        return self._service[1]

    def ensure_admin_access(self):
        """Checked before every decision, never cached: without administrator access the
        program cannot see every project, and would forward deletions of the ones it
        cannot see, or merge where it should not. An account can be demoted, or Admin
        Mode turned on, at any time."""
        self.service()
        status, _ = self.gitlab.call("GET", "application/statistics")
        if status != 200:
            raise GitLabError(f"the service token has no administrator access ({status}); "
                              "with Admin Mode on it also needs the admin_mode scope")

    def user(self, user_id):
        """The user, if an active human other than the service account."""
        user = self.gitlab.get(f"users/{int(user_id)}")
        if not user or user.get("state") != "active" or user.get("bot") or user["id"] == self.service()["id"]:
            return None
        return user

    def admin(self, user_id):
        """The user, if an active human administrator other than the service account."""
        user = self.user(user_id)
        return user if user and user.get("is_admin") else None

    def admins(self):
        users = self.gitlab.pages("users", {"admins": "true", "active": "true"})
        return [user for user in users if user.get("is_admin") and not user.get("bot")
                and user["id"] != self.service()["id"]]

    def identify(self, credentials):
        """The user who sent a request, checked as strictly as GitLab would for a
        deletion; None if the request could not have deleted anything."""
        if credentials.job:
            return None  # CI job tokens cannot delete projects or groups.
        if credentials.tokens or credentials.params:
            scopes = self.token_scopes(credentials)
            if scopes is None or "api" not in scopes:
                return None
            return self.current_user(credentials.tokens, credentials.params)
        if credentials.cookie:
            if not credentials.csrf:
                return None
            # A session counts only with a valid CSRF token, as for any GitLab write. This
            # write fails validation (400) without changing anything; 401 means the
            # session or token was not accepted.
            status, _ = self.gitlab.call("PUT", "user/preferences", data={},
                                         credentials={"Cookie": credentials.cookie, "X-CSRF-Token": credentials.csrf})
            if status == 401:
                return None
            if status not in (200, 400):
                raise GitLabError(f"checking the session returned {status}")
            return self.current_user({"Cookie": credentials.cookie}, {})
        return None

    def token_scopes(self, credentials):
        status, info = self.gitlab.call("GET", "personal_access_tokens/self", credentials.params or None,
                                        credentials=credentials.tokens)
        if status == 200 and isinstance(info, dict):
            return info.get("scopes") if info.get("active", True) and not info.get("revoked") else None
        if (credentials.tokens.get("Authorization") or "").lower().startswith("bearer ") or credentials.params.get("access_token"):
            status, info = self.gitlab.call("GET", "/oauth/token/info", credentials.params or None, credentials=credentials.tokens)
            if status == 200 and isinstance(info, dict):
                return info.get("scope") or info.get("scopes")
        if status in (401, 403, 404):
            return None
        raise GitLabError(f"checking the token scopes returned {status}")

    def current_user(self, headers, params):
        status, user = self.gitlab.call("GET", "user", params or None, credentials=headers)
        if status in (401, 403):
            return None
        if status != 200 or not isinstance(user, dict) or "id" not in user:
            raise GitLabError(f"identifying the requester returned {status}")
        return user

    # Votes -----------------------------------------------------------------
    def approvals(self, project, mr, versioned=True):
        """The head and the approvals that are fresh for it. GitLab CE keeps approvals
        across pushes, so freshness is judged here: an approval counts only when it is
        later than the latest diff version. A deletion request is counted unversioned:
        its branch is the program's own and nobody can push to it, so every approval is
        fresh and the versions, which GitLab writes a moment after the request, are not
        read. This program's own approvals never count. Returns (head, fresh [(user id,
        approved_at)], how many are stale)."""
        head, since = mr.get("sha"), None
        if versioned:
            versions = self.gitlab.get(f"projects/{project['id']}/merge_requests/{mr['iid']}/versions") or []
            dated = [(parse_time(version.get("created_at")), version) for version in versions]
            dated = [(when, version) for when, version in dated if when is not None]
            if not dated:
                raise GitLabError(f"!{mr['iid']} has no readable diff versions")
            since, latest = max(dated, key=lambda item: item[0])
            if not head or latest.get("head_commit_sha") != head:
                raise Unsettled(f"!{mr['iid']}: the latest diff version and the merge request head disagree (a push in progress)")
        approvals = self.gitlab.get(f"projects/{project['id']}/merge_requests/{mr['iid']}/approvals") or {}
        service_id = self.service()["id"]
        fresh, stale = [], 0
        for entry in approvals.get("approved_by", []):
            user_id = (entry.get("user") or {}).get("id")
            when = parse_time(entry.get("approved_at"))
            if not isinstance(user_id, int) or user_id == service_id:
                continue
            if since is not None and (when is None or when <= since):
                stale += 1
                continue
            fresh.append((user_id, entry.get("approved_at")))
        return head, fresh, stale

    def maintainer(self, project, user_id):
        """Whether the user is a Maintainer or Owner of the project, directly or through
        a group."""
        member = self.gitlab.get(f"projects/{project['id']}/members/all/{int(user_id)}")
        return bool(member) and member.get("access_level", 0) >= 40

    def eligible(self, roster, project):
        """The usernames who may sign for a roster on this project: those it names, and the
        project's Maintainers and Owners where @maintainer is named. Each is checked with
        user(), the same filter the count applies: active humans other than the service
        account (which is usually an Owner of the controlled groups itself)."""
        ids = set(roster.ids)
        if "@maintainer" in roster.wildcards:
            ids.update(member["id"] for member in self.gitlab.pages(f"projects/{project['id']}/members/all", {})
                       if member.get("access_level", 0) >= 40 and isinstance(member.get("id"), int))
        names = set()
        for user_id in ids:
            user = self.user(user_id)
            if user:
                names.add(user["username"])
        return sorted(names)

    def find_note(self, project, mr, wanted):
        """This program's most recent note on the request for which wanted(body) holds, or
        None: read page by page, newest first, until found or the last page is reached."""
        service_id = self.service()["id"]
        page = 1
        while True:
            batch = self.gitlab.get(f"projects/{project['id']}/merge_requests/{mr['iid']}/notes",
                                    {"sort": "desc", "order_by": "created_at", "per_page": 100, "page": page}) or []
            for note in batch:
                if (note.get("author") or {}).get("id") == service_id and wanted(note.get("body") or ""):
                    return note
            if len(batch) < 100:
                return None
            page += 1

    def memberships(self, user, rosters, project):
        """Indexes of the rosters this (active, human) user may sign for: named in it, an
        administrator where @admin is named, a Maintainer or Owner of the project where
        @maintainer is named."""
        found = set()
        for index, roster in enumerate(rosters):
            if user["id"] in roster.ids or ("@admin" in roster.wildcards and user.get("is_admin")) \
                    or ("@maintainer" in roster.wildcards and self.maintainer(project, user["id"])):
                found.add(index)
        return found

    def tally(self, project, mr, rosters, initiator_id=None, versioned=True):
        """Who signed the current head of a merge request, seated in the rosters: the
        fresh approvals (and the initiator of a deletion, who needs none) by people the
        rosters name, each checked as they are now; a person in several rosters is
        seated where needed and counted once."""
        head, fresh, stale = self.approvals(project, mr, versioned)
        voters = ([(initiator_id, None)] if initiator_id else []) + fresh
        candidates, seen = [], set()
        for user_id, when in voters:
            if user_id in seen:
                continue
            seen.add(user_id)
            user = self.user(user_id)
            if user:
                found = self.memberships(user, rosters, project)
                if found:
                    candidates.append((user, when, found))
        counts = [Count(roster) for roster in rosters]
        seated, complete = seat_voters([found for _, _, found in candidates], [roster.votes for roster in rosters])
        for (user, when, _), index in zip(candidates, seated):
            counts[index].signers.append((user, when))
        return Tally(head, counts, complete, stale)

    # The pre-receive hook ---------------------------------------------------
    def publish(self):
        """Write the controlled branches for ops/countersign/pre-receive: the service
        account's numeric id, then one "<group path> <branch>" line per controlled branch.
        Written whole and renamed into place, so the hook never reads half a file. Without
        the file the hook controls nothing, so a file that cannot be written refuses to start."""
        lines = [f"bot user-{self.service()['id']}"]  # compared with GL_ID by the hook
        lines += dict.fromkeys(f"{group} {branch}" for rule in self.rules.merges for group in rule.groups for branch in rule.branches)
        path = self.config.state_file
        try:
            with open(path + ".tmp", "w", encoding="utf-8") as handle:
                handle.write("\n".join(lines) + "\n")
            os.replace(path + ".tmp", path)
        except OSError as error:
            raise ConfigError(f"cannot write the controlled branch list {path} ({error.strerror}); is the countersign-state volume mounted?") from None

    # Hooks -----------------------------------------------------------------
    def claims(self, project_id, target_branch):
        """Whether some rule may care about a merge request event. Cheap and
        permissive: the worker verifies everything through the API."""
        if self.rules.delete and project_id == self.deletions.requests_project()["id"]:
            return True
        return any(target_branch in rule.branches for rule in self.rules.merges)

    def handle_hook(self, project_id, iid, kind):
        with self.lock:
            if self.rules.delete and project_id == self.deletions.requests_project()["id"] and self.deletions.handle_hook(iid, self.rules.delete):
                return
            if self.rules.merges:
                self.merges.handle_hook(project_id, iid, kind, self.rules.merges)


class DeleteRule:
    """Deleting a project or group. Governs the merge requests this program opens in the
    requests project; the initiator counts as a signer if a roster names them; enough
    votes in every roster delete the target."""

    def __init__(self, engine):
        self.engine = engine
        self.gitlab = engine.gitlab
        self.config = engine.config
        self._project = None

    # Lookups -------------------------------------------------------------
    def requests_project(self):
        if self._project is None:
            project = self.gitlab.get("projects/" + urllib.parse.quote(self.config.requests_project, safe=""))
            if not project or not project.get("default_branch"):
                raise GitLabError(f"requests project {self.config.requests_project} is missing or has no default branch")
            self._project = project
        return self._project

    def resolve(self, candidates):
        for kind, ref in candidates:
            for each in (("project", "group") if kind == "any" else (kind,)):
                found = self.gitlab.get(f"{each}s/" + urllib.parse.quote(ref, safe=""),
                                        {"with_projects": "false"} if each == "group" else None)
                if found:
                    return each, found
        return None

    def target(self, kind, target_id):
        return self.gitlab.get(f"{kind}s/{int(target_id)}", {"with_projects": "false"} if kind == "group" else None)

    def can_delete(self, kind, target, user):
        """GitLab lets Owners and administrators delete a project or group."""
        if self.engine.admin(user["id"]):
            return True
        if kind == "project" and (target.get("namespace") or {}).get("kind") == "user" \
                and (target.get("owner") or {}).get("id") == user["id"]:
            return True
        member = self.gitlab.get(f"{kind}s/{target['id']}/members/all/{int(user['id'])}")
        return bool(member) and member.get("access_level", 0) >= 50

    # Requests --------------------------------------------------------------
    def ours(self, mr):
        match = BRANCH.fullmatch(mr.get("source_branch") or "")
        if not match or (mr.get("author") or {}).get("id") != self.engine.service()["id"]:
            return None
        return match.group(1), int(match.group(2)), int(match.group(3))

    def open_request(self, kind, target_id):
        project = self.requests_project()
        for mr in self.gitlab.pages(f"projects/{project['id']}/merge_requests", {"state": "opened"}):
            parsed = self.ours(mr)
            if parsed and parsed[:2] == (kind, target_id):
                return mr
        return None

    def signers(self, rule, except_username):
        """The usernames the rosters name (administrators included where @admin is), for
        the request to mention."""
        found = []
        for roster in rule.rosters:
            found += roster.ids.values()
            if "@admin" in roster.wildcards:
                found += [admin["username"] for admin in self.engine.admins()]
        return [username for username in dict.fromkeys(found) if username != except_username]

    def create_request(self, kind, target, user, rule):
        project = self.requests_project()
        noun, path = NOUNS[kind], full_path(kind, target)
        branch = f"delete/{kind}-{target['id']}/u-{user['id']}-{int(time.time() * 1000)}"
        initiator = self.engine.user(user["id"])
        counted = bool(initiator and self.engine.memberships(initiator, rule.rosters, project))
        needs = "、".join(f"{flat(roster.name)} {roster.votes} 票" for roster in rule.rosters)
        lines = [
            f"@{user['username']} 申请删除{noun} `{path}`（ID {target['id']}）。",
            "",
            f"- 需要的签字：{needs}。" + ("发起人已计 1 票。" if counted else ""),
            "- 同意：名册里的人点 **Approve**。票数够了程序立即删除，删除对象进入回收站，保留期内管理员可以恢复。",
            "- 拒绝：关闭这个合并请求。",
        ]
        others = self.signers(rule, user["username"])
        if others:
            lines += ["", "请审批：" + " ".join(f"@{username}" for username in others)]
        # GitLab hides the Approve button on a merge request without changes, so the
        # request branch carries one commit that adds a file describing the request.
        self.gitlab.write("POST", f"projects/{project['id']}/repository/commits", {
            "branch": branch, "start_branch": project["default_branch"], "commit_message": f"删除{noun}：{path}",
            "actions": [{"action": "create", "file_path": f"requests/{branch[len('delete/'):].replace('/', '-')}.md",
                         "content": "\n".join(lines) + "\n"}]})
        data = {"source_branch": branch, "target_branch": project["default_branch"],
                "title": f"删除{noun}：{path}", "description": "\n".join(lines),
                "remove_source_branch": True, "assignee_ids": [user["id"]]}
        status, mr = self.gitlab.call("POST", f"projects/{project['id']}/merge_requests", data=data)
        if status in (400, 403, 422):
            # Assigning someone without access to the requests project can fail; the mention is enough.
            data.pop("assignee_ids")
            status, mr = self.gitlab.call("POST", f"projects/{project['id']}/merge_requests", data=data)
        if status != 201 or not isinstance(mr, dict):
            self.delete_branch(branch)
            raise GitLabError(f"creating the merge request returned {status}")
        log(f"REQUEST {kind} {target['id']} {printable(path)} by user {user['id']} -> !{mr['iid']}")
        return mr

    def count(self, mr, rule):
        """The tally of an open request. Caller holds the lock."""
        kind, target_id, initiator_id = self.ours(mr)
        return self.engine.tally(self.requests_project(), mr, rule.rosters, initiator_id, versioned=False)

    def settle(self, mr, rule, tally):
        """Execute an open request once every roster has its votes. Caller holds the lock."""
        kind, target_id, _ = self.ours(mr)
        if not tally.complete:
            return Outcome("pending", 403, f"删除需要凑够签字（{tally.seats()}），已转为删除申请：{mr['web_url']}", mr["web_url"])
        return self.execute(mr, kind, target_id, tally)

    def execute(self, mr, kind, target_id, tally):
        noun = NOUNS[kind]
        target = self.target(kind, target_id)
        if not target:
            self.finish(mr, f"{noun}（ID {target_id}）已不存在，未执行删除，申请关闭。")
            return Outcome("refuse", 404, f"{noun}已不存在", mr["web_url"])
        path = full_path(kind, target)
        if scheduled(target):
            self.finish(mr, f"{noun} `{path}` 已在回收站，未重复删除，申请关闭。")
            return Outcome("refuse", 409, f"{noun}已在回收站", mr["web_url"])
        # Counting took several calls; someone may have closed the request meanwhile.
        current = self.gitlab.get(f"projects/{self.requests_project()['id']}/merge_requests/{mr['iid']}")
        if not current or current.get("state") != "opened":
            log(f"SKIP {kind} {target_id}: !{mr['iid']} was closed while it was being counted")
            self.label(mr, "已拒绝")
            return Outcome("refuse", 409, "删除申请已关闭，未执行删除", mr["web_url"])
        # Retire the request before deleting: close it and remove its branch. GitLab
        # refuses to reopen a merge request whose source branch is gone, so a retired
        # request can never count its old approvals again. If either step fails,
        # nothing has been deleted.
        self.close(mr)
        try:
            self.remove_branch(mr["source_branch"])
        except GitLabError:
            self.report(mr, f"未执行删除：清理申请分支失败。申请已关闭；如仍需删除{noun} `{path}`，请重新发起。")
            raise
        # Record first, then act: the record names the signers and the target before the
        # deletion is sent, so it survives a crash or a lost answer. No record, no deletion.
        names = tally.signatures()
        try:
            self.note(mr, f"会签已凑齐，正在删除{noun} `{path}`（ID {target_id}）。\n\n{tally.table()}")
        except GitLabError as error:
            log(f"NOT EXECUTED {kind} {target_id} for !{mr['iid']}: the record could not be written: {error}")
            self.report(mr, f"未执行删除：无法写入执行记录。申请已关闭；如仍需删除{noun} `{path}`，请重新发起。")
            raise
        try:
            status, payload = self.gitlab.call("DELETE", f"{kind}s/{target_id}")
        except GitLabError as error:
            # The request went out but no answer came back; read the target back before
            # calling the outcome unknown.
            if self.gone(kind, target_id):
                log(f"EXECUTED {kind} {target_id} {printable(path)} for !{mr['iid']} approved by {tally.signer_ids()} "
                    f"(answer lost, confirmed by reading back: {error})")
                self.report(mr, self.done_note(noun, path, names))
                self.label(mr, "已删除")
                return Outcome("executed", 202, "202 Accepted", mr["web_url"])
            log(f"UNKNOWN {kind} {target_id} for !{mr['iid']}: {error}")
            unknown = (f"删除{noun} `{path}` 的结果待确认：请求已发出，但没有收到 GitLab 的答复。"
                       f"请查看该{noun}是否已进入回收站；没有的话请重新发起。")
            self.report(mr, unknown + "申请已关闭。")
            return Outcome("refuse", 504, unknown + f"申请已关闭：{mr['web_url']}", mr["web_url"])
        if status not in (200, 202, 204):
            message = payload.get("message") if isinstance(payload, dict) else None
            reason = f"GitLab 返回 {status}" + (f"（{message}）" if message else "")
            self.report(mr, f"删除{noun} `{path}` 失败：{reason}。申请已关闭；处理后如仍需删除，请重新发起。")
            log(f"FAILED {kind} {target_id} for !{mr['iid']}: {status}")
            return Outcome("refuse", 502, f"删除没有执行：{reason}。申请已关闭：{mr['web_url']}", mr["web_url"])
        log(f"EXECUTED {kind} {target_id} {printable(path)} for !{mr['iid']} approved by {tally.signer_ids()}")
        self.report(mr, self.done_note(noun, path, names))
        self.label(mr, "已删除")
        return Outcome("executed", 202, "202 Accepted", mr["web_url"])

    def label(self, mr, name):
        """Put a label on the request so that executed and refused requests can be listed;
        the label is created in the requests project when missing. Only information:
        failing changes nothing."""
        project = self.requests_project()
        try:
            labels = self.gitlab.get(f"projects/{project['id']}/labels", {"search": name}) or []
            if not any(label.get("name") == name for label in labels):
                status, _ = self.gitlab.call("POST", f"projects/{project['id']}/labels", data={"name": name, "color": LABELS[name]})
                if status not in (201, 409):  # 409: created meanwhile
                    raise GitLabError(f"creating the label returned {status}")
            self.gitlab.write("PUT", f"projects/{project['id']}/merge_requests/{mr['iid']}", {"add_labels": name})
        except GitLabError as error:
            log(f"WARN could not label !{mr['iid']} {name}: {error}")

    @staticmethod
    def done_note(noun, path, names):
        return f"已删除{noun} `{path}`，签字人：{names}。{noun}{DONE_MARK}。"

    def noted(self, mr, mark):
        """Whether this program already left a note carrying the mark on the request."""
        return self.engine.find_note(self.requests_project(), mr, lambda body: mark in body) is not None

    def gone(self, kind, target_id):
        """Whether the target is in the recycle bin or no longer exists; False when it is
        still there or cannot be read."""
        try:
            target = self.target(kind, target_id)
        except GitLabError:
            return False
        return target is None or scheduled(target)

    def note(self, mr, body):
        project = self.requests_project()
        self.gitlab.write("POST", f"projects/{project['id']}/merge_requests/{mr['iid']}/notes", {"body": body})

    def report(self, mr, body):
        """A note after the outcome is settled; failing to write it changes nothing."""
        try:
            self.note(mr, body)
        except GitLabError as error:
            log(f"could not note the outcome on !{mr['iid']}: {error}")

    def close(self, mr):
        project = self.requests_project()
        self.gitlab.write("PUT", f"projects/{project['id']}/merge_requests/{mr['iid']}", {"state_event": "close"})

    def finish(self, mr, body):
        self.note(mr, body)
        self.close(mr)
        self.delete_branch(mr["source_branch"])

    def remove_branch(self, branch):
        project = self.requests_project()
        status, _ = self.gitlab.call("DELETE", f"projects/{project['id']}/repository/branches/" + urllib.parse.quote(branch, safe=""))
        if status not in (204, 404):
            raise GitLabError(f"removing the request branch returned {status}")

    def delete_branch(self, branch):
        """Best-effort cleanup for requests that were not executed."""
        try:
            self.remove_branch(branch)
        except GitLabError as error:
            log(f"could not delete branch {printable(branch)}: {error}")

    # Entry points ----------------------------------------------------------
    def handle_deletion(self, candidates, credentials):
        user = self.engine.identify(credentials)
        if user is None:
            return Outcome("refuse", 401, "无法确认你的身份或权限，删除没有执行。请在网页上登录后操作，"
                           "或使用有 api 权限的令牌。")
        found = self.resolve(candidates)
        # Checked after the lookup, not before: an unresolved target only proves that
        # nothing is there if the token still had administrator access afterwards.
        self.engine.ensure_admin_access()
        if found is None:
            return Outcome("forward")  # Not a project or group: some other DELETE route.
        kind, target = found
        noun, path = NOUNS[kind], full_path(kind, target)
        if not self.can_delete(kind, target, user):
            log(f"REFUSE {kind} {target['id']} for user {user['id']}: not an Owner or administrator")
            return Outcome("refuse", 404, "404 Not Found")
        if scheduled(target):
            return Outcome("refuse", 403, f"{noun} {path} 已在回收站，到保留期满时自动删除，不能提前删除；"
                           "需要恢复时请管理员在回收站操作。")
        with self.engine.lock:
            rule = self.engine.rules.delete
            mr = self.open_request(kind, target["id"]) or self.create_request(kind, target, user, rule)
            try:
                tally = self.count(mr, rule)
            except GitLabError as error:
                # The request exists; GitLab may not have finished writing it. Nothing is
                # lost: the next event on the request counts it again.
                log(f"WARN {kind} {target['id']}: !{mr['iid']} cannot be counted yet ({error}); the next event recounts")
                return Outcome("pending", 403, f"已转为删除申请，稍后计票：{mr['web_url']}", mr["web_url"])
            return self.settle(mr, rule, tally)

    def handle_hook(self, iid, rule):
        """Any event on one of our requests recounts it, so a missed Approve is caught by
        the next event. Caller holds the lock."""
        mr = self.gitlab.get(f"projects/{self.requests_project()['id']}/merge_requests/{iid}")
        if not mr or not self.ours(mr):
            return False
        if mr.get("state") == "opened":
            self.settle(mr, rule, self.count(mr, rule))
        elif mr.get("state") in ("closed", "merged"):
            self.delete_branch(mr["source_branch"])
            if not any(label in mr.get("labels", []) for label in LABELS):
                if (mr.get("closed_by") or {}).get("id") != self.engine.service()["id"]:
                    self.label(mr, "已拒绝")  # closed by someone: refused
                elif self.noted(mr, DONE_MARK):
                    self.label(mr, "已删除")  # executed by this program; the label did not stick the first time
        return True


class MergeRule:
    """Merging into a controlled branch. Governs merge requests whose target branch is
    controlled, in projects under a controlled group; when several rules cover one, the
    rosters of all of them must be satisfied, one vote per person across all of them;
    enough votes merge the request at the approved head, as the service account.
    GitLab itself still applies the project's own merge checks."""

    def __init__(self, engine):
        self.engine = engine
        self.gitlab = engine.gitlab

    def merge_request(self, project, iid):
        return self.gitlab.get(f"projects/{project['id']}/merge_requests/{int(iid)}")

    # Events ----------------------------------------------------------------
    def handle_hook(self, project_id, iid, kind, rules):
        """kind is count (any event: recount) or pushed (new commits arrived). Caller holds
        the lock."""
        project = self.gitlab.get(f"projects/{int(project_id)}")
        if not project or not any(rule.scopes(project) for rule in rules):
            return
        mr = self.merge_request(project, iid)
        if not mr:
            return
        rosters = [roster for rule in rules if rule.covers(project, mr.get("target_branch")) for roster in rule.rosters]
        if not rosters:
            return
        where = f"!{mr['iid']} in {printable(project.get('path_with_namespace'))}"
        if mr.get("state") != "opened":
            return
        try:
            if kind == "pushed":
                return self.note_stale(project, mr, where, rosters)
            self.settle(project, mr, where, rosters)
        except Unsettled as error:
            log(f"WARN {where}: {error}; the next event recounts")

    def settle(self, project, mr, where, rosters):
        tally = self.engine.tally(project, mr, rosters)
        ours = bool(mr.get("merge_when_pipeline_succeeds")) and (mr.get("merge_user") or {}).get("id") == self.engine.service()["id"]
        if tally.complete:
            if mr.get("draft"):
                log(f"DRAFT {where} at {tally.head}: signed by {tally.signer_ids()}, merges once the draft mark is removed")
                return self.set_status(project, mr, self.status(project, mr, tally, "draft"))
            if ours and self.last_record(project, mr) == self.record(mr, tally):
                return  # Already set to merge when the pipeline succeeds, for these signers; GitLab cancels that if the head changes.
            if ours:
                # The record changed while the pipeline runs (one more signed, one withdrew with
                # enough left, one signed again, or the record note was deleted): the merge
                # commit must carry the current record, so set it up again.
                self.cancel(project, mr, where, "the record differs from the latest one registered")
            self.set_status(project, mr, self.status(project, mr, tally, "pending"))
            outcome = self.execute(project, mr, tally, where)
            if outcome:
                self.set_status(project, mr, self.status(project, mr, tally, outcome))
            return
        log(f"COUNT {where} at {tally.head}: {tally.seats()}" + (f", {tally.stale} stale" if tally.stale else ""))
        if ours:
            self.cancel(project, mr, where, "approvals no longer suffice")  # before anything that could fail
        self.set_status(project, mr, self.status(project, mr, tally, "pending"))

    def cancel(self, project, mr, where, why):
        """Take back the automatic merge this program set up. A 409 means GitLab would not:
        fine when the automatic merge is no longer set, a failure when it still is."""
        status, _ = self.gitlab.call("POST", f"projects/{project['id']}/merge_requests/{mr['iid']}/cancel_auto_merge")
        if status == 409:
            current = self.merge_request(project, mr["iid"]) or {}
            if current.get("merge_when_pipeline_succeeds"):
                raise GitLabError(f"cancelling the automatic merge of {where} returned 409 and it is still set")
        elif status not in (200, 201):
            raise GitLabError(f"cancelling the automatic merge of {where} returned {status}")
        log(f"CANCEL merge {where}: {why}, automatic merge withdrawn")

    def execute(self, project, mr, tally, where):
        self.engine.ensure_admin_access()
        # Counting took several calls: read the request again and merge exactly the head
        # that was counted. GitLab also refuses (409) if the head moved in between.
        current = self.merge_request(project, mr["iid"])
        if not current or current.get("state") != "opened" or current.get("sha") != tally.head:
            log(f"SKIP merge {where}: the head moved while it was being counted")
            return
        if current.get("target_branch") != mr.get("target_branch"):
            # A retarget leaves the head as it was, so neither check above nor GitLab's own
            # sha check sees it; the votes were counted for another branch. (GitLab opens a
            # new diff version on a retarget, so the recount it triggers finds them stale.)
            log(f"SKIP merge {where}: the target branch changed while it was being counted")
            return
        if project.get("merge_method") == "ff":
            log(f"WARN merge {where}: the project fast-forwards, so no merge commit will carry the record")
        record = self.record(current, tally)
        # Record first, then act: the signatures are on the merge request before the
        # merge is sent, so a crash or a lost answer cannot lose them. No record, no merge.
        # It is written again only when it differs from the latest record on the request
        # (the head or the signers changed), however often GitLab refuses.
        try:
            if self.last_record(project, current) != record:
                self.note(project, current, RECORD_LEAD + record)
        except GitLabError as error:
            log(f"NOT EXECUTED merge {where}: the record could not be written: {error}")
            raise
        data = {"sha": tally.head, "merge_commit_message": self.commit_message(project, current, tally)}
        path = f"projects/{project['id']}/merge_requests/{mr['iid']}/merge"
        try:
            status, payload = self.gitlab.call("PUT", path, data=data)
            if status == 405:
                # GitLab will not merge yet (a pipeline still running, for one): ask it to
                # merge when the pipeline succeeds, at this head. It cancels that on a push.
                status, payload = self.gitlab.call("PUT", path, data=dict(data, auto_merge=True))
        except GitLabError as error:
            # No answer: read the request back before calling the outcome unknown.
            try:
                after = self.merge_request(project, mr["iid"])
            except GitLabError:
                after = None
            if after and after.get("state") == "merged" and (after.get("merge_user") or {}).get("id") == self.engine.service()["id"]:
                log(f"EXECUTED merge {where} at {tally.head} (answer lost, confirmed by reading back: {error})")
                return "merged"
            log(f"UNKNOWN merge {where} at {tally.head}: {error}")
            self.report(project, current, f"合并 {tally.head} 的结果待确认：请求已发出，但没有收到 GitLab 的答复。请查看该 MR 是否已合并。")
            return None
        signers = tally.signer_ids()
        if status == 200 and isinstance(payload, dict) and payload.get("state") == "merged":
            log(f"EXECUTED merge {where} at {tally.head} signed by {signers}")
            return "merged"
        if status == 200 and isinstance(payload, dict) and payload.get("merge_when_pipeline_succeeds"):
            log(f"AUTOMERGE {where} at {tally.head} signed by {signers}: merges when the pipeline succeeds")
            return "automerge"
        message = payload.get("message") if isinstance(payload, dict) else None
        reason = f"GitLab 返回 {status}" + (f"（{message}）" if message else "")
        if status == 409:
            log(f"ABANDON merge {where}: the head moved ({message or 409})")
            self.report(project, current, f"合并未执行：提交 {tally.head} 已不是最新的头提交（{reason}），本次会签作废。")
            return
        log(f"FAILED merge {where} at {tally.head}: {status} {printable(message)}")
        self.report(project, current, f"合并未执行（提交 {tally.head}）：{reason}。会签记录保留；下一次 Approve、取消 Approve 或编辑 MR 的事件会重新计票。")

    def note_stale(self, project, mr, where, rosters):
        """After a push the earlier approvals no longer count: the status note says so,
        with the signatures cleared; when there were none, it is simply brought up to date."""
        tally = self.engine.tally(project, mr, rosters)
        if tally.stale:
            log(f"STALE {where}: {tally.stale} earlier approval(s) do not count for {tally.head}")
        self.set_status(project, mr, self.status(project, mr, tally, "pushed" if tally.stale else "pending"))

    # The status note -----------------------------------------------------------
    def status(self, project, mr, tally, phase):
        """What the status note says in a phase: pending (who still has to sign), pushed
        (the signatures were voided by a push), draft, automerge or merged."""
        bot = self.engine.service()["username"]
        done, total = tally.progress()
        if phase == "merged":
            return f"{STATUS_MARK}已由 {bot} 合并，会签记录见下方留言和合并提交信息。"
        if phase == "automerge":
            return f"{STATUS_MARK}会签已齐（{total}/{total}），流水线成功后由 {bot} 合并。"
        if phase == "draft":
            return f"{STATUS_MARK}签字已齐（{total}/{total}），MR 仍是草稿；去掉草稿标记后自动合并。"
        if phase == "pushed":
            title = f"推送了新提交（{tally.head[:8]}），此前的签字作废，请重新 Approve："
        else:
            title = f"合入 {cell(mr.get('target_branch'))} 需要会签" + (f"（已签 {done}/{total} 个名册）" if done else "") + "，请以下名册里的人点 Approve："
        rows = []
        for count in tally.counts:
            people = self.engine.eligible(count.roster, project)
            who = " ".join(f"@{name}" for name in people) if 0 < len(people) <= MAX_LISTED else f"名册内 {len(people)} 人"
            signed = "、".join(f"{cell(user.get('name')) or cell(user['username'])} {display_time(when)[11:16]}" for user, when in count.signers)
            signed = f"✅ {signed}" if count.complete() else f"{len(count.signers)}/{count.votes} {signed}" if signed else "0"
            rows.append(f"| {cell(count.name)} | {who} | {count.votes} | {signed} |")
        parts = [title, "\n".join([STATUS_HEAD, *rows])]
        if 0 < done < total:
            parts.append("还差：" + "、".join(cell(count.name) for count in tally.counts if not count.complete()))
        parts.append(f"签齐后由 {bot} 自动合并；推新提交后此前的签字作废，要重新签。")
        return STATUS_MARK + "\n\n".join(parts)

    def status_note(self, project, mr):
        """This program's status note on the request, or None (never posted, or deleted)."""
        return self.engine.find_note(project, mr, lambda body: body.startswith(STATUS_MARK))

    def set_status(self, project, mr, body):
        """Post the status note once, then edit it; an unchanged text is left alone. GitLab
        notifies the people mentioned when the note is posted, not when it is edited. The
        note is information, not the record: failing to write it changes nothing."""
        try:
            found = self.status_note(project, mr)
            if found is None:
                self.note(project, mr, body)
            elif (found.get("body") or "") != body:
                self.gitlab.write("PUT", f"projects/{project['id']}/merge_requests/{mr['iid']}/notes/{found['id']}", {"body": body})
        except GitLabError as error:
            log(f"could not update the status note on !{mr['iid']}: {error}")

    # Records ---------------------------------------------------------------
    @staticmethod
    def reference(mr, tally):
        return [f"签字对应的提交：{tally.head}", f"合并请求：{flat(mr.get('web_url')) or '!' + str(mr['iid'])}"]

    def record(self, mr, tally):
        """The record as it goes on the merge request: Markdown, a table of the signatures,
        then the head and the request as paragraphs of their own (GitLab would otherwise
        run adjacent lines together)."""
        return "\n\n".join([tally.table(), *self.reference(mr, tally)])

    def commit_message(self, project, mr, tally):
        """The same record as plain text: Git does not render Markdown."""
        reference = flat((mr.get("references") or {}).get("full")) or f"{project.get('path_with_namespace')}!{mr['iid']}"
        return (f"Merge branch '{flat(mr.get('source_branch'))}' into '{flat(mr.get('target_branch'))}'\n\n"
                f"{flat(mr.get('title'))}\n\n会签记录：\n" + "\n".join(tally.lines())
                + "\n\n" + "\n".join(self.reference(mr, tally)) + f"\n\nSee merge request {reference}")

    def note(self, project, mr, body):
        self.gitlab.write("POST", f"projects/{project['id']}/merge_requests/{mr['iid']}/notes", {"body": body})

    def report(self, project, mr, body):
        """A note after the outcome is settled, once per distinct text; failing to write
        it changes nothing."""
        try:
            if not self.noted(project, mr, body):
                self.note(project, mr, body)
        except GitLabError as error:
            log(f"could not note the outcome on !{mr['iid']}: {error}")

    def last_record(self, project, mr):
        """The countersign record this program left on the request most recently, or
        None. Only the latest one tells what GitLab holds: the signers may return to an
        earlier combination after a later one was registered."""
        note = self.engine.find_note(project, mr, lambda body: body.startswith(RECORD_LEAD))
        return (note.get("body") or "")[len(RECORD_LEAD):] if note else None

    def noted(self, project, mr, *marks):
        """Whether this program already left a note carrying all the marks."""
        return self.engine.find_note(project, mr, lambda body: all(mark in body for mark in marks)) is not None


def full_path(kind, target):
    return target.get("path_with_namespace" if kind == "project" else "full_path") or str(target.get("id"))


def scheduled(target):
    return bool(target.get("marked_for_deletion_on") or target.get("marked_for_deletion_at"))


PAGE = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
body{{margin:0;background:#f7f7f8;color:#28282f;font:15px/1.75 -apple-system,"PingFang SC","Microsoft YaHei",sans-serif}}
main{{max-width:640px;margin:10vh auto;padding:28px 32px;background:#fff;border:1px solid #e3e3e8;border-radius:8px}}
h1{{margin:0 0 12px;font-size:20px}}
p{{margin:12px 0;word-break:break-word}}
</style>
</head>
<body>
<main>
<h1>{title}</h1>
<p>{message}</p>
</main>
</body>
</html>
"""
PAGE_HEADERS = {
    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
}


class Responder(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "countersign"
    sys_version = ""

    def log_message(self, format, *args):
        """Forwarded traffic is not logged; decisions are logged explicitly."""

    def _refuse(self, status, method, reason):
        log(f"REJECT {status} {method} {printable(request_path(self.path))} from {printable(self.headers.get('X-Real-IP'), 64)}: {reason}")
        return self._respond(status, "text/plain; charset=utf-8", f"{reason}\n".encode("utf-8"))

    def _respond(self, status, content_type, body, extra=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for name, value in (extra or {}).items():
            self.send_header(name, value)
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _length(self, method):
        if self.headers.get_all("Transfer-Encoding"):
            self._refuse(400, method, "request bodies must arrive with Content-Length (enable proxy_request_buffering)")
            return None
        lengths = set(self.headers.get_all("Content-Length") or [])
        if len(lengths) > 1 or not all(re.fullmatch(r"[0-9]{1,15}", value.strip()) for value in lengths):
            self._refuse(400, method, "invalid Content-Length")
            return None
        return int(lengths.pop()) if lengths else 0


class Handler(Responder):
    """Requests from GitLab's bundled Nginx."""

    def do_GET(self):
        if self.path == "/healthz":
            return self._respond(200, "text/plain; charset=utf-8", b"ok\n")
        return self._handle()

    def _handle(self):
        method = self.command.upper()
        length = self._length(method)
        if length is None:
            return
        if method == "POST" and request_path(self.path) == CHECK_PATH:
            return self._respond(200, "text/plain; charset=utf-8", b"countersign: requests reach this service\n")
        if self.server.engine.rules.delete is None:
            return self._forward(method, length)
        imports = method == "POST" and import_endpoint(self.path)
        candidates = deletion_candidates(self.path)
        if not candidates and not imports:
            return self._forward(method, length)
        if method == "DELETE" or override_header_deletes(self.headers):
            return self._deletion(method, length, candidates)
        if method != "POST":
            return self._forward(method, length)  # Rack only applies _method to POST.
        if length <= MAX_INSPECTED_BODY:
            body = self.rfile.read(length) if length else b""
            if len(body) != length:
                return self._refuse(400, method, "incomplete request body")
            if requests_delete(method, self.headers, body):
                return self._deletion(method, length, candidates, body)
            if imports and import_overwrites(self.path, self.headers, body):
                return self._refuse_import(method)
            return self._forward(method, length, body)
        if imports and import_overwrites(self.path, self.headers, b""):
            return self._refuse_import(method)
        media = media_types(self.headers)
        multipart = any(item.startswith("multipart/") for item in media)
        if media & {"", "application/x-www-form-urlencoded"} or (imports and not multipart):
            return self._refuse(413, method, "form body too large to inspect")
        if not multipart:
            return self._forward(method, length)  # Rack does not read _method from other types.
        # Large uploads (such as attachments or import archives) are streamed. Their part
        # headers are checked on the way; if one names a watched field, the rest is never sent.
        boundaries = set().union(*(multipart_boundaries(value) for value in content_types(self.headers)))
        if not boundaries:
            return self._refuse(413, method, "large multipart body without a boundary cannot be inspected")
        return self._forward(method, length, boundaries=boundaries, fields=("_method", "overwrite") if imports else ("_method",))

    do_POST = do_DELETE = do_PUT = do_PATCH = do_HEAD = do_OPTIONS = _handle

    def _refuse_import(self, method):
        log(f"REFUSE 403 {method} {printable(request_path(self.path))}: import would overwrite a project")
        message = "启用删除会签时，导入不能覆盖已有工程（覆盖会删除原工程）。请导入到新路径，或先为原工程走删除申请。"
        return self._respond(403, "application/json", json.dumps({"message": message}, ensure_ascii=False).encode("utf-8"))

    def _deletion(self, method, length, candidates, body=None):
        if body is None:
            if length > MAX_INSPECTED_BODY:
                return self._refuse(413, method, "deletion request body too large")
            body = self.rfile.read(length) if length else b""
            if len(body) != length:
                return self._refuse(400, method, "incomplete request body")
        if not candidates:
            return self._forward(method, length, body)  # An import endpoint used with DELETE: not a project.
        try:
            outcome = self.server.engine.deletions.handle_deletion(candidates, Credentials(self, body))
        except GitLabError as error:
            log(f"ERROR {method} {printable(request_path(self.path))}: {error}")
            outcome = Outcome("refuse", 503, f"删除申请暂时无法创建，删除没有执行。请联系管理员检查 countersign：{error}")
        if outcome.kind == "forward":
            return self._forward(method, length, body)
        if outcome.kind == "refuse" and outcome.status != 404:
            log(f"REFUSE {outcome.status} {method} {printable(request_path(self.path))}")
        if self._wants_json():
            return self._respond(outcome.status, "application/json",
                                 json.dumps({"message": outcome.message}, ensure_ascii=False).encode("utf-8"))
        if outcome.url and outcome.kind in ("pending", "executed"):
            # The browser lands on the merge request, which explains what happens next.
            return self._respond(303, "text/plain; charset=utf-8", b"", {"Location": outcome.url})
        titles = {401: "无法确认身份", 404: "找不到", 503: "暂时无法处理", 504: "删除结果待确认"}
        page = PAGE.format(title=titles.get(outcome.status, "无法删除"), message=html.escape(outcome.message))
        return self._respond(outcome.status, "text/html; charset=utf-8", page.encode("utf-8"), PAGE_HEADERS)

    def _wants_json(self):
        if request_path(self.path).lower().startswith("/api/"):
            return True
        return "text/html" not in (self.headers.get("Accept") or "")

    def _forward_headers(self):
        listed = {token.strip().lower() for value in self.headers.get_all("Connection") or [] for token in value.split(",")}
        return [(name, value) for name, value in self.headers.items()
                if name.lower() not in HOP_BY_HOP and name.lower() not in listed and name.lower() != KEY_HEADER.lower()]

    def _forward(self, method, length, body=None, boundaries=None, fields=("_method",)):
        gitlab = self.server.engine.gitlab
        try:
            key = gitlab.key()
        except GitLabError as error:
            log(f"ERROR forwarding {method} {printable(request_path(self.path))}: {error}")
            return self._respond(502, "text/plain; charset=utf-8", b"countersign cannot reach GitLab\n")
        connection = http.client.HTTPConnection(gitlab.host, gitlab.port, timeout=UPSTREAM_TIMEOUT)
        try:
            try:
                connection.putrequest(method, self.path, skip_host="Host" in self.headers, skip_accept_encoding=True)
                for name, value in self._forward_headers():
                    connection.putheader(name, value)
                connection.putheader(KEY_HEADER, key)
                connection.putheader("Connection", "close")
                connection.endheaders()
                if body is not None:
                    connection.send(body)
                else:
                    remaining = length
                    watch = MultipartWatch(boundaries, fields) if boundaries else None
                    while remaining:
                        chunk = self.rfile.read(min(CHUNK, remaining))
                        if not chunk:
                            raise ConnectionError("client closed the connection before sending the body")
                        if watch and watch.suspicious(chunk):
                            connection.close()
                            return self._refuse(413, method, f"large multipart body has a {'/'.join(fields)} part; refused unsent")
                        connection.send(chunk)
                        remaining -= len(chunk)
                response = connection.getresponse()
            except (OSError, http.client.HTTPException) as error:
                log(f"upstream error for {method} {printable(request_path(self.path))}: {error}")
                return self._respond(502, "text/plain; charset=utf-8", b"GitLab upstream unavailable\n")
            listed = {token.strip().lower() for token in (response.getheader("Connection") or "").split(",")}
            self.send_response_only(response.status, response.reason)
            for name, value in response.getheaders():
                if name.lower() not in HOP_BY_HOP and name.lower() not in listed:
                    self.send_header(name, value)
            # One request per connection; a body without Content-Length ends at close.
            self.send_header("Connection", "close")
            self.end_headers()
            if method != "HEAD":
                while True:
                    chunk = response.read(CHUNK)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
        finally:
            connection.close()


class HookHandler(Responder):
    """GitLab system hooks, on a port GitLab's Nginx never routes to."""

    def do_POST(self):
        length = self._length("POST")
        if length is None:
            return
        if length > MAX_HOOK_BODY:
            return self._refuse(413, "POST", "hook body too large")
        body = self.rfile.read(length) if length else b""
        try:
            payload = json.loads(body)
        except ValueError:
            return self._refuse(400, "POST", "hook body is not JSON")
        key = self.server.interesting(payload)
        if key is not None and not self.server.enqueue(key):
            return self._refuse(503, "POST", f"too many queued hook events; dropped project {key[0]} !{key[1]} ({key[2]})")
        return self._respond(202, "text/plain; charset=utf-8", b"queued\n")

    def do_GET(self):
        return self._respond(200, "text/plain; charset=utf-8", b"ok\n") if self.path == "/healthz" else self._respond(404, "text/plain", b"")


class HookQueue:
    """Bounded queue of (project id, iid, kind) keys; a key already waiting is not
    queued twice, since one pass counts all approvals."""

    def __init__(self, engine):
        self.engine = engine
        self.queue = queue.Queue(MAX_QUEUED_HOOKS)
        self.waiting = set()
        self.guard = threading.Lock()
        threading.Thread(target=self.work, daemon=True).start()

    def interesting(self, payload):
        """The queue key for a merge request event some rule may care about, else None.
        The payload is only a notification: everything is read again from the API."""
        if not isinstance(payload, dict) or payload.get("object_kind") != "merge_request":
            return None
        attributes = payload.get("object_attributes") or {}
        iid = attributes.get("iid")
        project_id = (payload.get("project") or {}).get("id")
        if not isinstance(iid, int) or not isinstance(project_id, int):
            return None
        action = attributes.get("action")
        if action == "merge":
            return None  # a merged request has nothing left to count
        kind = "pushed" if action == "update" and attributes.get("oldrev") else "count"
        try:
            if not self.engine.claims(project_id, attributes.get("target_branch")):
                return None
        except GitLabError as error:
            log(f"ERROR handling a system hook: {error}")
            return None
        return project_id, iid, kind

    def enqueue(self, key):
        with self.guard:
            if key in self.waiting:
                return True
            try:
                self.queue.put_nowait(key)
            except queue.Full:
                return False
            self.waiting.add(key)
            return True

    def work(self):
        while True:
            key = self.queue.get()
            with self.guard:
                self.waiting.discard(key)
            try:
                self.engine.handle_hook(*key)
            except GitLabError as error:
                log(f"ERROR handling a system hook: {error}")
            except Exception as error:  # Keep the worker alive; the next event re-counts.
                log(f"ERROR handling a system hook: {type(error).__name__}: {error}")
            finally:
                self.queue.task_done()

    def join(self):
        self.queue.join()


def make_servers(engine, host="0.0.0.0", port=LISTEN_PORT, hook_port=HOOK_PORT):
    server = ThreadingHTTPServer((host, port), Handler)
    server.daemon_threads = True
    server.engine = engine
    hooks = ThreadingHTTPServer((host, hook_port), HookHandler)
    hooks.daemon_threads = True
    hooks.queue = HookQueue(engine)
    hooks.interesting = hooks.queue.interesting
    hooks.enqueue = hooks.queue.enqueue
    return server, hooks


def main():
    try:
        config = load_config(os.environ)
    except ConfigError as error:
        log(f"configuration error: {error}")
        return 2
    # PID 1 in a container ignores SIGTERM unless a handler is installed.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    # Anything wrong at start refuses to start, including GitLab not answering: Docker
    # restarts the container, and until it runs, deletions routed here get a 502.
    try:
        engine = Engine(config, GitLab(config.upstream, config.token_file, config.key_file))
    except ConfigError as error:
        log(f"configuration error: {error}")
        return 2
    except GitLabError as error:
        log(f"ERROR starting: {error}")
        return 1
    server, hooks = make_servers(engine)
    threading.Thread(target=hooks.serve_forever, daemon=True).start()
    log(f"listening on :{LISTEN_PORT} (hooks on :{HOOK_PORT}); rules from {config.rules_file}")
    try:
        server.serve_forever()
    finally:
        server.server_close()
        hooks.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
