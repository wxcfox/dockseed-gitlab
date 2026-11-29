#!/usr/bin/env bash
# Offline countersign tests: standard-library unittest against a local stub GitLab.
set -euo pipefail
umask 077
repo=$(cd "$(dirname "$0")/.." && pwd -P)
python=
for candidate in python3 python3.13 python3.12 python3.11; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import tomllib' >/dev/null 2>&1; then
        python=$candidate
        break
    fi
done
if [[ -z $python ]]; then
    printf 'FAIL: a python3 with tomllib (3.11+) is required. Without one, run the tests in Docker:\n' >&2
    printf '  docker run --rm -v "$PWD":/repo -w /repo python:3.12-alpine sh -c '"'"'apk add -q bash && bash tests/countersign.sh'"'"'\n' >&2
    exit 1
fi

# The pre-receive hook: POSIX sh, a temporary controlled-branch list, GitLab's variables, and a
# stand-in git that reports whether the repository already has branches.
hook=$repo/ops/countersign/pre-receive
work=$(mktemp -d "${TMPDIR:-/tmp}/countersign-hook.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
printf 'bot user-90\nexample-group/regulated main\nexample-group/regulated release\nother/team main\n' > "$work/controlled"
printf 'bot user-90\n' > "$work/bot-only"
mkdir "$work/bin"
cat > "$work/bin/git" <<'GIT'
#!/bin/sh
[ -n "$FAKE_GIT_FAILS" ] && exit 128
printf '%s' "$FAKE_REFS"
GIT
chmod 755 "$work/bin/git"
zero=$(printf '0%.0s' $(seq 40)); before=$(printf 'a%.0s' $(seq 40)); after=$(printf 'b%.0s' $(seq 40))
hook_cases=0
hook_case() {  # name expected-exit project GL_ID GL_USERNAME stdin [list file]
    local name=$1 expected=$2 project=$3 id=$4 user=$5 input=$6 list=${7:-$work/controlled} status=0 output
    output=$(printf '%s\n' "$input" | PATH="$work/bin:$PATH" COUNTERSIGN_CONTROLLED=$list GL_PROJECT_PATH=$project GL_ID=$id GL_USERNAME=$user sh "$hook" 2>&1) || status=$?
    if [[ $status != "$expected" ]]; then
        printf 'FAIL: pre-receive / %s: exit %s, expected %s\n%s\n' "$name" "$status" "$expected" "$output" >&2
        exit 1
    fi
    if [[ $expected = 1 ]]; then
        [[ $output == "GL-HOOK-ERR: "*"是会签受控分支，只能由会签合并（countersign）"* ]] || { printf 'FAIL: pre-receive / %s: message %s\n' "$name" "$output" >&2; exit 1; }
    else
        [[ -z $output ]] || { printf 'FAIL: pre-receive / %s: unexpected output %s\n' "$name" "$output" >&2; exit 1; }
    fi
    hook_cases=$((hook_cases + 1))
    printf 'PASS: countersign / pre-receive / %s\n' "$name"
}
export FAKE_REFS="$before refs/heads/main"  # an ordinary repository with a branch already
hook_case "a maintainer cannot update a controlled branch" 1 example-group/regulated/app user-2 alice "$before $after refs/heads/main"
hook_case "the service account may, by its user id" 0 example-group/regulated/app user-90 countersign-bot "$before $after refs/heads/main"
hook_case "the service account's name with another id does not" 1 example-group/regulated/app user-91 countersign-bot "$before $after refs/heads/main"
hook_case "no id at all is an ordinary user" 1 example-group/regulated/app "" countersign-bot "$before $after refs/heads/main"
hook_case "a deploy key is an ordinary user" 1 example-group/regulated/app key-4 "" "$before $after refs/heads/main"
hook_case "other branches are not controlled" 0 example-group/regulated/app user-2 alice "$before $after refs/heads/develop"
hook_case "projects in subgroups are controlled" 1 example-group/regulated/sub/lib user-2 alice "$before $after refs/heads/release"
hook_case "a group that only shares the prefix is not" 0 example-group/regulated-x/app user-2 alice "$before $after refs/heads/main"
hook_case "a project named like the group is not" 0 example-group/regulated-app user-2 alice "$before $after refs/heads/main"
hook_case "every controlled group counts" 1 other/team/app user-2 alice "$before $after refs/heads/main"
hook_case "deleting a controlled branch is refused" 1 example-group/regulated/app user-2 alice "$after $zero refs/heads/main"
hook_case "creating a controlled branch where branches exist is refused" 1 example-group/regulated/app user-2 alice "$zero $after refs/heads/main"
zero256=$(printf '0%.0s' $(seq 64)); after256=$(printf 'b%.0s' $(seq 64))
hook_case "deleting a controlled branch is refused in a SHA-256 repository" 1 example-group/regulated/app user-2 alice "$after256 $zero256 refs/heads/main"
hook_case "tags are not branches" 0 example-group/regulated/app user-2 alice "$before $after refs/tags/v1"
hook_case "one controlled ref refuses the whole push" 1 example-group/regulated/app user-2 alice "$before $after refs/heads/develop
$before $after refs/heads/main"
hook_case "no list controls nothing" 0 example-group/regulated/app user-2 alice "$before $after refs/heads/main" "$work/missing"
hook_case "a list without branches controls nothing" 0 example-group/regulated/app user-2 alice "$before $after refs/heads/main" "$work/bot-only"
hook_case "the bot line is not a group" 0 bot/user-90 user-2 alice "$before $after refs/heads/user-90"
export FAKE_REFS=""  # an empty repository: the first branch may be created
hook_case "creating the first branch of a repository is allowed" 0 example-group/regulated/app user-2 alice "$zero $after refs/heads/main"
hook_case "creating the first branch of a SHA-256 repository is allowed" 0 example-group/regulated/app user-2 alice "$zero256 $after256 refs/heads/main"
hook_case "deleting is refused even then" 1 example-group/regulated/app user-2 alice "$after $zero refs/heads/main"
export FAKE_GIT_FAILS=1 FAKE_REFS="$before refs/heads/main"  # git not usable: creation passes rather than blocking a new project
hook_case "creation passes when git cannot be asked" 0 example-group/regulated/app user-2 alice "$zero $after refs/heads/main"
hook_case "an update is still refused when git cannot be asked" 1 example-group/regulated/app user-2 alice "$before $after refs/heads/main"
unset FAKE_GIT_FAILS
printf 'All %s pre-receive hook cases passed.\n' "$hook_cases"

"$python" -I - "$repo/ops/countersign/countersign.py" "$repo/ops/countersign/gitlab.rb.example" "$repo/ops/countersign/rules.toml.example" <<'PY'
import contextlib
import copy
import hashlib
import http.client
import importlib.util
import io
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
import urllib.parse
from email.message import Message
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

spec = importlib.util.spec_from_file_location("countersign", sys.argv[1])
dc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dc)

SHA_A, SHA_B, SHA_M, SHA_D = "a" * 40, "b" * 40, "c" * 40, "d" * 40


def headers(**values):
    message = Message()
    for name, value in values.items():
        message[name.replace("_", "-")] = value
    return message


def multipart(boundary, *parts):
    body = b""
    for head, value in parts:
        body += b"--" + boundary + b"\r\n" + head + b"\r\n\r\n" + value + b"\r\n"
    return body + b"--" + boundary + b"--\r\n"


class Candidates(unittest.TestCase):
    def check(self, path, expected):
        self.assertEqual(dc.deletion_candidates(path), expected, path)

    def test_project_and_group_destroy_routes(self):
        self.check("/example-group/team/app", [("any", "example-group/team/app")])
        self.check("/example-group/app?permanently_delete=true", [("any", "example-group/app")])
        self.check("/groups/example-group/team", [("group", "example-group/team")])
        self.check("/example-group", [("group", "example-group")])
        self.check("/alice/project", [("any", "alice/project")])

    def test_admin_area_routes(self):
        self.check("/admin/projects/example-group/team/app", [("project", "example-group/team/app")])
        self.check("/admin/groups/example-group", [("group", "example-group")])
        self.check("/admin/projects/app", [])

    def test_api_routes_take_one_raw_segment(self):
        self.check("/api/v4/projects/123", [("project", "123")])
        self.check("/api/v4/projects/example-group%2Fapp", [("project", "example-group/app")])
        self.check("/api/v4/groups/example-group%2Fteam/", [("group", "example-group/team")])
        self.check("/api/v4/projects/123.json", [("project", "123.json"), ("project", "123")])
        self.check("/api/v4/projects/123.x~", [("project", "123.x~"), ("project", "123")])
        self.check("/API/V4/Projects/7", [("project", "7")])
        self.check("/api/v4/%70rojects/123", [("project", "123")])
        self.check("/api/v4/projects/1/x/../../2", [("project", "2")])
        for path in ("/api/v4/projects/123/members/5", "/api/v4/projects", "/api/v4/projects/a/b", "/api/graphql", "/api/v4/users/5"):
            self.check(path, [])

    def test_encoded_separators_outside_the_id_are_read_like_gitlabs_router(self):
        # Grape lets %2F stand for a "/" of the route itself; only the id keeps its %2F.
        self.check("/api/v4%2Fprojects/123", [("project", "123")])
        self.check("/api/v4/projects%2F123", [("project", "123")])
        self.check("/api%2Fv4%2Fgroups%2F7", [("group", "7")])
        self.check("/api/v4%2fprojects/example-group%2Fapp", [("project", "example-group/app")])
        self.check("/api/v4/projects/1%2F2", [("project", "1/2")])
        self.check("/api/v4%2Fprojects%2F123/members/5", [])
        self.assertTrue(dc.import_endpoint("/api/v4%2Fprojects/import"))
        self.assertFalse(dc.import_endpoint("/api/v4/projects/import%2Fx"))

    def test_format_suffix_and_dotted_paths(self):
        self.check("/example-group/app.json", [("any", "example-group/app.json"), ("any", "example-group/app")])
        self.check("/example-group/app.atom!", [("any", "example-group/app.atom!"), ("any", "example-group/app")])
        self.check("/example-group/a.b.c", [("any", "example-group/a.b.c"), ("any", "example-group/a"), ("any", "example-group/a.b")])
        self.check("/example-group/my.project", [("any", "example-group/my.project"), ("any", "example-group/my")])

    def test_paths_are_normalized_like_gitlab(self):
        self.check("//example-group//team/app", [("any", "example-group/team/app")])
        self.check("/%65xample-group/app", [("any", "example-group/app")])
        self.check("/example-group%2Fapp", [("any", "example-group/app")])
        self.check("/alice/../example-group/app", [("any", "example-group/app")])
        self.check("/example-group/app/-/..", [("any", "example-group/app")])
        self.check("http://gitlab.example.com/example-group/app", [("any", "example-group/app")])
        self.check("/o/default/example-group/app", [("any", "o/default/example-group/app"), ("any", "example-group/app")])

    def test_import_endpoints(self):
        for path in ("/api/v4/projects/import", "/api/v4/projects/remote-import?x=1", "/api/v4/projects/Remote-Import-S3",
                     "/api/v4/projects/import.json", "/api/v4/projects/remote-import.json", "/api/v4/projects/remote-import-s3.JSON?overwrite=true"):
            self.assertTrue(dc.import_endpoint(path), path)
        for path in ("/api/v4/projects/importer", "/api/v4/groups/import", "/import/gitlab_project"):
            self.assertFalse(dc.import_endpoint(path), path)

    def test_dash_scoped_paths_are_not_candidates(self):
        for path in ("/example-group/app/-/issues/3", "/groups/example-group/-/group_members/3", "/-/profile", "/"):
            self.check(path, [])


class DeleteDetection(unittest.TestCase):
    def deletes(self, method, body=b"", **header_values):
        return dc.requests_delete(method, headers(**header_values), body)

    def test_delete_method_and_override_header(self):
        self.assertTrue(self.deletes("DELETE"))
        self.assertTrue(self.deletes("POST", X_HTTP_Method_Override="delete"))
        self.assertTrue(self.deletes("POST", X_HTTP_Method_Override=" DELETE "))

    def test_urlencoded_method_override(self):
        form = "application/x-www-form-urlencoded"
        for body in (b"_method=delete&authenticity_token=x", b"authenticity_token=x&_method=DELETE",
                     b"%5Fmethod=delete", b"a=1;_method=delete", b"a=1& _method=delete", b"_method=delete+"):
            self.assertTrue(self.deletes("POST", body, Content_Type=form), body)
        self.assertTrue(self.deletes("POST", b"_method=delete", Content_Type=form + "; charset=UTF-8"))

    def test_missing_content_type_is_parsed_as_form(self):
        self.assertTrue(self.deletes("POST", b"_method=delete"))

    def test_multipart_method_override(self):
        boundary = b"----boundary7"
        variants = [
            multipart(boundary, (b'Content-Disposition: form-data; name="_method"', b"delete")),
            multipart(boundary, (b'Content-Disposition: form-data; name="project[name]"', b"x"),
                      (b'Content-Disposition: form-data; name="_method"\r\nContent-Type: text/plain', b"delete")),
            multipart(boundary, (b"content-disposition: form-data; name=_method", b"DELETE")),
        ]
        for body in variants:
            self.assertTrue(self.deletes("POST", body, Content_Type='multipart/form-data; boundary="----boundary7"'), body)
            self.assertTrue(self.deletes("POST", body, Content_Type="multipart/form-data; boundary=----boundary7"), body)
        # Without a boundary Rack falls back to parsing the body as urlencoded.
        self.assertTrue(self.deletes("POST", b"_method=delete", Content_Type="multipart/form-data"))

    def test_rack_parsing_quirks(self):
        # Rack ends the media type at ";" or ",".
        self.assertTrue(self.deletes("POST", b"_method=delete", Content_Type="application/x-www-form-urlencoded,x"))
        # Rack's greedy boundary match picks the last boundary=.
        body = multipart(b"b", (b'Content-Disposition: form-data; name="_method"', b"delete"))
        self.assertTrue(self.deletes("POST", body, Content_Type="multipart/form-data; boundary=aboundary=b"))
        # Rack also names a part after its Content-ID.
        body = multipart(b"b0", (b"Content-ID: _method", b"delete"))
        self.assertTrue(self.deletes("POST", body, Content_Type="multipart/form-data; boundary=b0"))
        # The media type does not matter for small bodies: reading more only refuses more.
        self.assertTrue(self.deletes("POST", b"_method=delete", Content_Type="text/plain"))

    def test_import_overwrite_detection(self):
        form = headers(Content_Type="application/x-www-form-urlencoded")
        self.assertTrue(dc.import_overwrites("/api/v4/projects/import?overwrite=true", headers(), b""))
        self.assertTrue(dc.import_overwrites("/api/v4/projects/import", form, b"path=x&overwrite=1"))
        self.assertTrue(dc.import_overwrites("/api/v4/projects/remote-import", headers(Content_Type="application/json"),
                                             b'{"url": "https://x", "path": "x", "Overwrite": true}'))
        body = multipart(b"b0", (b'Content-Disposition: form-data; name="overwrite"', b"yes"))
        self.assertTrue(dc.import_overwrites("/api/v4/projects/import", headers(Content_Type="multipart/form-data; boundary=b0"), body))
        for target, body in (("/api/v4/projects/import?overwrite=false", b""), ("/api/v4/projects/import", b"overwrite=0"),
                             ("/api/v4/projects/import", b'{"overwrite": false}'), ("/api/v4/projects/import", b"path=x")):
            self.assertFalse(dc.import_overwrites(target, form, body), (target, body))

    def test_normal_posts_are_not_deletions(self):
        boundary = b"b0"
        settings = multipart(boundary, (b'Content-Disposition: form-data; name="_method"', b"patch"),
                             (b'Content-Disposition: form-data; name="project[description]"', b"delete old files"),
                             (b'Content-Disposition: form-data; name="project[avatar]"; filename="avatar.png"', b"delete"))
        self.assertFalse(self.deletes("POST", settings, Content_Type="multipart/form-data; boundary=b0"))
        # Deliberate over-match: any part header mentioning _method counts, even a file name.
        odd = multipart(boundary, (b'Content-Disposition: form-data; name="file"; filename="_method"', b"delete"))
        self.assertTrue(self.deletes("POST", odd, Content_Type="multipart/form-data; boundary=b0"))
        self.assertFalse(self.deletes("POST", b"_method=patch&description=delete", Content_Type="application/x-www-form-urlencoded"))
        self.assertFalse(self.deletes("POST", b'{"_method":"delete"}', Content_Type="application/json"))
        self.assertFalse(self.deletes("PUT", b"_method=delete", Content_Type="application/x-www-form-urlencoded"))


class LargeUploadScan(unittest.TestCase):
    def feed(self, body, boundary=b"b0", size=7):
        watch = dc.MultipartWatch({boundary})
        return any(watch.suspicious(body[i:i + size]) for i in range(0, len(body), size))

    def test_file_contents_never_trigger(self):
        text = b"def helper_method_name; end\n" + b'<input name="_method" value="delete">\n' + b"--b0x"
        body = multipart(b"b0", (b'Content-Disposition: form-data; name="file"; filename="notes.txt"', text * 50))
        self.assertFalse(self.feed(body))

    def test_method_part_is_found_across_chunk_edges(self):
        body = multipart(b"b0", (b'Content-Disposition: form-data; name="file"; filename="a"', b"x" * 100),
                         (b'Content-Disposition: form-data; name="_method"', b"delete"))
        for size in (1, 3, 7, 64, len(body)):
            self.assertTrue(self.feed(body, size=size), size)

    def test_endless_part_header_is_refused(self):
        self.assertTrue(self.feed(b"--b0\r\nX-Pad: " + b"a" * (dc.MAX_PART_HEADER + 10), size=4096))

    def test_watched_fields_follow_the_endpoint(self):
        body = multipart(b"b0", (b'Content-Disposition: form-data; name="overwrite"', b"true"))
        self.assertFalse(self.feed(body))
        watch = dc.MultipartWatch({b"b0"}, ("_method", "overwrite"))
        self.assertTrue(any(watch.suspicious(body[i:i + 5]) for i in range(0, len(body), 5)))


class NginxRouting(unittest.TestCase):
    """Emulates the map in gitlab.rb.example: decoded, normalized $uri decides
    whether a request goes to countersign."""

    @classmethod
    def setUpClass(cls):
        text = open(sys.argv[2], encoding="utf-8").read()
        block = re.search(r'map "\$countersign_override:\$request_method:\$uri" \$countersign_route \{(.*?)\n  \}', text, re.S).group(1)
        cls.rules = [(re.compile(regex), value) for regex, value in re.findall(r'^\s*"~([^"]+)" ([01]);', block, re.M)]
        assert len(cls.rules) == 7, cls.rules
        assert "rewrite ^ /.countersign-route last;" in text and "listen 8932;" in text
        assert 'if ($http_x_countersign_key != "REPLACE_WITH_UPSTREAM_KEY")' in text
        assert 'proxy_set_header X-Countersign-Key "";' in text and "8933" not in text
        internal = text[text.index("listen 8932;"):]
        assert "access_log off;" in internal[:internal.index("}")], "the 8932 server block must not log request lines (they may carry tokens)"
        assert "deletion" not in text.lower().replace("deletion_candidates", "")

    @staticmethod
    def normalized(raw):
        segments = []
        for segment in urllib.parse.unquote(raw.split("?", 1)[0]).split("/"):
            if segment == "..":
                segments = segments[:-1]
            elif segment not in ("", "."):
                segments.append(segment)
        uri = "/" + "/".join(segments)
        return uri + "/" if raw.split("?", 1)[0].endswith("/") and uri != "/" else uri

    def routed(self, method, raw, override=""):
        key = f"{1 if override else 0}:{method}:{self.normalized(raw)}"
        return next((value == "1" for pattern, value in self.rules if pattern.search(key)), False)

    def test_every_deletion_shape_reaches_countersign(self):
        for method, raw in (("POST", "/example-group/app"), ("DELETE", "/example-group/app"),
                            ("POST", "/groups/example-group/team"), ("POST", "/example-group"),
                            ("POST", "/admin/projects/example-group/app"), ("POST", "/admin/groups/example-group"),
                            ("DELETE", "/api/v4/projects/123"), ("DELETE", "/api/v4/projects/example-group%2Fapp"),
                            ("DELETE", "/api%2Fv4/projects/a%2Fb"), ("DELETE", "/api/v4/%70rojects/123"),
                            ("DELETE", "/api/v4%2Fprojects/123"), ("DELETE", "/api/v4/projects%2F123"),
                            ("DELETE", "//api/v4//groups//7/"), ("POST", "/api/v4/groups/7"),
                            ("DELETE", "/-/../api/v4/projects/123"), ("DELETE", "/users/../example-group/app"),
                            ("DELETE", "/example-group/app.git"), ("DELETE", "/example-group/app.git/"),
                            ("DELETE", "/example-group/app/-/"), ("POST", "/o/default/example-group/app"),
                            ("DELETE", "/API/v4/projects/1"), ("POST", "/.countersign")):
            self.assertTrue(self.routed(method, raw), (method, raw))
        self.assertTrue(self.routed("PUT", "/example-group/app", override="DELETE"))
        self.assertTrue(self.routed("GET", "/anything", override="delete"))

    def test_busy_paths_go_straight_to_gitlab(self):
        for method, raw in (("POST", "/example-group/app.git/git-receive-pack"), ("POST", "/example-group/app/-/issues"),
                            ("POST", "/users/sign_in"), ("POST", "/api/graphql"), ("POST", "/api/v4/jobs/request"),
                            ("POST", "/uploads/user"), ("POST", "/admin/application_settings"), ("POST", "/-/autocomplete"),
                            ("GET", "/example-group/app"), ("PUT", "/api/v4/projects/1"), ("POST", "/oauth/token")):
            self.assertFalse(self.routed(method, raw), (method, raw))


def delete_rule(votes, name="管理员", members='["@admin"]'):
    return f'[[rule]]\naction = "delete"\nrosters = [{{ name = "{name}", votes = {votes}, members = {members} }}]\n'


def merge_rule(groups='["example-group/controlled"]', branches='["main", "release"]',
               rosters='[{ name = "r", votes = 1, members = ["alice"] }]'):
    return f'[[rule]]\naction = "merge"\ngroups = {groups}\nbranches = {branches}\nrosters = {rosters}\n'


class RulesSyntax(unittest.TestCase):
    """The rules file is checked field by field before GitLab is asked anything."""

    def test_the_example_file_parses(self):
        rules = dc.parse_rules(open(sys.argv[3], encoding="utf-8").read())
        self.assertEqual([rule.action for rule in rules.rules], ["delete", "merge"])
        self.assertEqual([(roster.name, roster.votes, roster.wildcards, roster.usernames) for roster in rules.delete.rosters],
                         [("管理员", 2, ["@admin"], [])])
        merge = rules.merges[0]
        self.assertEqual((merge.groups, merge.branches), (["example-group/regulated"], ["main"]))
        self.assertEqual([(roster.name, roster.votes, roster.wildcards, roster.usernames) for roster in merge.rosters],
                         [("研发负责人", 1, ["@maintainer"], []), ("质量放行", 1, [], ["alice", "bob"])])
        self.assertTrue(merge.covers({"namespace": {"full_path": "example-group/regulated/sub"}}, "main"))
        self.assertFalse(merge.covers({"namespace": {"full_path": "example-group/regulated-tools"}}, "main"))
        self.assertFalse(merge.covers({"namespace": {"full_path": "example-group/regulated"}}, "develop"))

    def test_an_empty_file_parses_to_no_rules(self):
        for text in ("", "rule = []", "# nothing yet\n"):  # the service then refuses to start
            rules = dc.parse_rules(text)
            self.assertEqual((rules.delete, rules.merges, rules.describe()),
                             (None, [], ["no rules: deletions are forwarded, merge requests are left alone"]))

    def test_every_field_is_required_and_checked(self):
        roster = '[{ name = "r", votes = 1, members = ["alice"] }]'
        cases = {
            "not toml = = =": "not valid TOML",
            "other = 1": "only [[rule]] tables",
            "rule = 1": "array of tables",
            '[rule]\naction = "delete"': "array of tables",
            'rule = [1]': "rule 1 is not a table",
            f'[[rule]]\nrosters = {roster}': "action must be",
            f'[[rule]]\naction = "erase"\nrosters = {roster}': "action must be",
            f'[[rule]]\naction = "delete"\ngroups = ["g"]\nrosters = {roster}': "needs exactly these fields: action, rosters",
            f'[[rule]]\naction = "delete"\nrosters = {roster}\nextra = 1': "needs exactly these fields",
            f'[[rule]]\naction = "merge"\ngroups = ["g"]\nrosters = {roster}': "action, branches, groups, rosters",
            merge_rule(groups="[]"): "groups must be a non-empty array",
            merge_rule(groups='["/g"]'): "groups must be a non-empty array of group paths",
            merge_rule(groups='["g/"]'): "group paths",
            merge_rule(groups='["g", "g"]'): "groups repeats an entry",
            merge_rule(groups='[1]'): "group paths",
            merge_rule(branches="[]"): "branches must be a non-empty array",
            merge_rule(branches='["main", "rel ease"]'): "exact branch names",
            merge_rule(branches='["release/*"]'): "exact branch names",
            merge_rule(branches='["main", "main"]'): "branches repeats an entry",
            '[[rule]]\naction = "delete"\nrosters = []': "rosters must be a non-empty array",
            '[[rule]]\naction = "delete"\nrosters = [1]': "needs exactly name, votes and members",
            '[[rule]]\naction = "delete"\nrosters = [{ name = "r", votes = 1 }]': "needs exactly name, votes and members",
            '[[rule]]\naction = "delete"\nrosters = [{ name = "r", votes = 1, members = ["@admin"], extra = 1 }]': "exactly name, votes and members",
            delete_rule(1, name=" "): "name must be a non-empty string",
            '[[rule]]\naction = "delete"\nrosters = [{ name = 1, votes = 1, members = ["@admin"] }]': "name must be a non-empty string",
            delete_rule(0): "votes must be a positive integer",
            delete_rule(-1): "votes must be a positive integer",
            delete_rule("true"): "votes must be a positive integer",
            delete_rule("1.0"): "votes must be a positive integer",
            delete_rule('"1"'): "votes must be a positive integer",
            delete_rule(1, members="[]"): "members must be a non-empty array of strings",
            delete_rule(1, members="[1]"): "members must be a non-empty array of strings",
            delete_rule(1, members='["alice", "alice"]'): "members repeats an entry",
            delete_rule(1, members='["-alice"]'): "is not a GitLab username",
            delete_rule(1, members='["a b"]'): "is not a GitLab username",
            delete_rule(1, members='[""]'): "is not a GitLab username",
            delete_rule(2, members='["alice"]'): "votes (2) exceed the members listed (1)",
            delete_rule(1, members='["@maintainer"]'): "@maintainer is not allowed in a delete rule (only @admin)",
            delete_rule(1, members='["@owner"]'): "@owner is not allowed in a delete rule",
            merge_rule(rosters='[{ name = "r", votes = 1, members = ["@admin"] }]'): "@admin is not allowed in a merge rule (only @maintainer)",
            delete_rule(1) + delete_rule(1): "only one delete rule",
            f'[[rule]]\naction = ["merge"]\nrosters = {roster}': "action must be",
            f'[[rule]]\naction = 1\nrosters = {roster}': "action must be",
            '[[rule]]\naction = "delete"\nrosters = "r"': "rosters must be a non-empty array",
            '[[rule]]\naction = "delete"\nrosters = { name = "r" }': "rosters must be a non-empty array",
            merge_rule(groups='"g"'): "groups must be a non-empty array",
            merge_rule(branches='{ a = 1 }'): "branches must be a non-empty array",
            '[[rule]]\naction = "delete"\nrosters = [{ name = ["r"], votes = 1, members = ["@admin"] }]': "name must be a non-empty string",
            '[[rule]]\naction = "delete"\nrosters = [{ name = "r", votes = [1], members = ["@admin"] }]': "votes must be a positive integer",
            '[[rule]]\naction = "delete"\nrosters = [{ name = "r", votes = 1, members = "alice" }]': "members must be a non-empty array of strings",
            '[[rule]]\naction = "delete"\nrosters = [{ name = "r", votes = 1, members = [["alice"]] }]': "members must be a non-empty array of strings",
            '[[rule]]\naction = "delete"\nrosters = [[1]]': "needs exactly name, votes and members",
            '[[rule]]\naction = "delete"\nrosters = [{ name = "r", votes = 1, members = ["@admin"] }, { name = "r", votes = 1, members = ["alice"] }]':
                "two rosters have the same name",
        }
        for text, reason in cases.items():
            with self.assertRaisesRegex(dc.ConfigError, re.escape(reason), msg=text):
                dc.parse_rules(text)

    def test_votes_may_exceed_the_listed_members_when_a_wildcard_is_among_them(self):
        rules = dc.parse_rules(merge_rule(rosters='[{ name = "r", votes = 3, members = ["@maintainer", "alice"] }]'))
        roster = rules.merges[0].rosters[0]
        self.assertEqual((roster.votes, roster.wildcards, roster.usernames), (3, ["@maintainer"], ["alice"]))
        self.assertEqual(roster.describe(), "r needs 3 of @maintainer + 0 users")  # resolved against GitLab later

    def test_roster_names_are_flattened(self):
        rules = dc.parse_rules(delete_rule(1, name="管理员\\n/close"))
        self.assertEqual(rules.delete.rosters[0].name, "管理员 /close")


class Configuration(unittest.TestCase):
    def test_defaults(self):
        config = dc.load_config({})
        self.assertEqual((config.requests_project, config.rules_file), ("", "/run/secrets/countersign/rules.toml"))
        self.assertEqual((config.token_file, config.key_file, config.upstream),
                         ("/run/secrets/countersign/token", "/run/secrets/countersign/upstream-key", ("gitlab", 8932)))

    def test_settings_are_checked(self):
        self.assertEqual(dc.load_config({"COUNTERSIGN_REQUESTS_PROJECT": "/a/b/"}).requests_project, "a/b")
        self.assertEqual(dc.load_config({"COUNTERSIGN_RULES_FILE": " /etc/rules.toml "}).rules_file, "/etc/rules.toml")
        for env in ({"COUNTERSIGN_REQUESTS_PROJECT": "19"}, {"COUNTERSIGN_REQUESTS_PROJECT": "a b/c"},
                    {"COUNTERSIGN_GITLAB_URL": "https://gitlab"}, {"COUNTERSIGN_GITLAB_URL": "http://gitlab/api"}):
            with self.assertRaises(dc.ConfigError, msg=env):
                dc.load_config(env)

    def test_timestamps(self):
        early, late = dc.parse_time("2026-11-29T01:00:00.000Z"), dc.parse_time("2026-11-29T09:00:00+08:00")
        self.assertEqual(early, late)
        self.assertLess(early, dc.parse_time("2026-11-29 01:00:01Z"))
        self.assertIsNone(dc.parse_time("yesterday"))
        self.assertIsNone(dc.parse_time(None))
        self.assertEqual(dc.display_time("2026-11-29T05:36:59.123Z"), "2026-11-29 05:36:59 +00:00")
        self.assertEqual(dc.display_time("2026-11-29T13:36:59.000+08:00"), "2026-11-29 13:36:59 +08:00")
        self.assertEqual(dc.display_time("2026-11-29T13:36:59-03:30"), "2026-11-29 13:36:59 -03:30")
        self.assertEqual(dc.display_time("yesterday\n/close"), "yesterday /close")
        self.assertEqual(dc.cell("a|b\nc"), "a\\|b c")

class Seating(unittest.TestCase):
    def test_a_voter_in_two_rosters_is_seated_where_needed_and_counted_once(self):
        self.assertEqual(dc.seat_voters([{0, 1}], [1, 1]), ([0], False))
        self.assertEqual(dc.seat_voters([{0, 1}, {0}], [1, 1]), ([1, 0], True))
        self.assertEqual(dc.seat_voters([{0}, {0, 1}], [1, 1]), ([0, 1], True))
        self.assertEqual(dc.seat_voters([{0}, {0}, {1}], [2, 1]), ([0, 0, 1], True))
        self.assertEqual(dc.seat_voters([{0}, {0}, {0, 1}], [1, 2]), ([0, 0, 1], False))
        self.assertEqual(dc.seat_voters([], [1]), ([], False))
        self.assertEqual(dc.seat_voters([], []), ([], True))


KEY = "k" * 40
FRESH = "2026-11-29T02:00:00.000Z"  # after the first diff version of every test merge request
CONTROLLED = {"kind": "group", "full_path": "example-group/controlled"}
BASE_STATE = {
    "users": {
        1: {"id": 1, "username": "root", "is_admin": True, "state": "active", "bot": False},
        2: {"id": 2, "username": "alice", "is_admin": True, "state": "active", "bot": False},
        3: {"id": 3, "username": "bob", "is_admin": True, "state": "active", "bot": False},
        4: {"id": 4, "username": "carol", "name": "Carol", "is_admin": False, "state": "active", "bot": False},
        5: {"id": 5, "username": "dave", "is_admin": True, "state": "blocked", "bot": False},
        6: {"id": 6, "username": "dev1", "name": "张三", "is_admin": False, "state": "active", "bot": False},
        7: {"id": 7, "username": "dev2", "name": "王五", "is_admin": False, "state": "active", "bot": False},
        8: {"id": 8, "username": "qa1", "name": "李四", "is_admin": False, "state": "active", "bot": False},
        9: {"id": 9, "username": "both", "name": "赵六", "is_admin": False, "state": "active", "bot": False},
        90: {"id": 90, "username": "countersign-bot", "is_admin": True, "state": "active", "bot": False},
        92: {"id": 92, "username": "admin-without-mode", "is_admin": True, "state": "active", "bot": False},
        95: {"id": 95, "username": "group_50_bot", "name": "roster token", "is_admin": False, "state": "active", "bot": True},
        97: {"id": 97, "username": "dev3", "name": "周七", "is_admin": False, "state": "active", "bot": False},
    },
    # credential -> (user id, personal access token scopes or None for OAuth/session)
    "credentials": {"PRIVATE-TOKEN=svc-token": (90, ["api"]), "PRIVATE-TOKEN=alice-pat": (2, ["api"]),
                    "PRIVATE-TOKEN=admin-mode-token": (92, ["api"]),
                    "PRIVATE-TOKEN=carol-pat": (4, ["api"]), "PRIVATE-TOKEN=carol-read": (4, ["read_api"]),
                    "private_token=bob-pat": (3, ["api"]), "Authorization=Bearer bob-oauth": (3, None),
                    "Authorization=Bearer carol-oauth-read": (4, None),
                    "Cookie=_gitlab_session=carol": (4, None), "Cookie=_gitlab_session=alice": (2, None),
                    "Cookie=_gitlab_session=bob": (3, None)},
    "oauth_scopes": {"bob-oauth": ["api"], "carol-oauth-read": ["read_user"]},
    "projects": {
        10: {"id": 10, "path_with_namespace": "example-group/app", "namespace": {"kind": "group", "full_path": "example-group"}},
        11: {"id": 11, "path_with_namespace": "example-group/team/lib", "namespace": {"kind": "group", "full_path": "example-group/team"}},
        12: {"id": 12, "path_with_namespace": "carol/sandbox", "namespace": {"kind": "user", "full_path": "carol"}, "owner": {"id": 4}},
        13: {"id": 13, "path_with_namespace": "example-group/old", "namespace": {"kind": "group", "full_path": "example-group"},
             "marked_for_deletion_on": "2026-12-01"},
        30: {"id": 30, "path_with_namespace": "example-group/requests", "namespace": {"kind": "group", "full_path": "example-group"},
             "default_branch": "main"},
        # Under the controlled group (directly and in subgroups); 62 only looks alike.
        60: {"id": 60, "path_with_namespace": "example-group/controlled/app", "namespace": CONTROLLED},
        61: {"id": 61, "path_with_namespace": "example-group/controlled/sub/lib",
             "namespace": {"kind": "group", "full_path": "example-group/controlled/sub"}},
        62: {"id": 62, "path_with_namespace": "example-group/controlled-tools/app", "namespace": {"kind": "group", "full_path": "example-group/controlled-tools"}},
    },
    "groups": {20: {"id": 20, "full_path": "example-group", "name": "example-group"},
               21: {"id": 21, "full_path": "example-group/team", "name": "team"},
               40: {"id": 40, "full_path": "example-group/controlled", "name": "controlled"},
               41: {"id": 41, "full_path": "example-group/controlled/sub", "name": "sub"}},
    # Effective project and group memberships, as GET .../members/all/:user_id reports them.
    "members": {("project", 10, 4): 50, ("project", 11, 4): 30, ("group", 21, 4): 50,
                ("project", 61, 4): 30, ("project", 61, 6): 50, ("project", 61, 7): 40},
    "branches": {"main"},
    "commits": [],
    "labels": [],          # labels created in the requests project: (name, color)
    "labels_fail": False,
    "mrs": {},            # (project id, iid) -> merge request
    "approvals": {},      # (project id, iid) -> [user id or (user id, approved_at)]
    "versions": {},       # (project id, iid) -> diff versions
    "notes": [],          # (project id, iid, body[, author id])
    "note_edits": [],     # (project id, iid, note id)
    "merge_calls": [],    # (project id, iid, data, notes on the request so far)
    "cancelled": [],
    "deleted": [],
    "forwarded": [],
    "api_calls": [],
    "mr_gets": {},
    "unfinished": set(),         # (project id, iid) of requests GitLab has not finished writing
    "approvals_not_ready": False,  # the first approvals read of an unfinished request fails
    "cancel_refused": False,       # cancel_auto_merge answers 409 but leaves the automatic merge set
    "retarget_on_mr_get": 0,
    "delete_status": 202,
    "reject_assignee": False,
    "fail_notes_from": None,  # fail every note once this many exist
    "fail_close": False,
    "close_on_count": False,
    "statistics_denied": False,
    "demote_after_check": False,
    "service_demoted": False,
    "fail_branch_delete": False,
    "drop_delete_response": False,
    "fail_readback": False,
    "readback_fails": False,
    "mr_readback_fails": False,
    "drop_merge_response": False,
    "move_head_on_merge": False,
    "move_head_on_mr_get": None,
    "delete_calls": 0,
}


class StubGitLab(BaseHTTPRequestHandler):
    """GitLab behind the internal port: every request needs the upstream key."""
    protocol_version = "HTTP/1.1"
    state = None

    def log_message(self, *args):
        pass

    def reply(self, status, payload=None, extra=(), raw=None):
        body = raw if raw is not None else (b"" if payload is None else json.dumps(payload).encode())
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for name, value in extra:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def page(self, items, query):
        size, number = int(query.get("per_page", ["20"])[0]), int(query.get("page", ["1"])[0])
        return self.reply(200, items[(number - 1) * size:number * size])

    def caller(self, query):
        """(user id, PAT scopes) for the request's credential; session writes need the CSRF token."""
        for name in ("PRIVATE-TOKEN", "Authorization", "Cookie"):
            if self.headers.get(name):
                return self.state["credentials"].get(f"{name}={self.headers[name]}")
        if query.get("private_token"):
            return self.state["credentials"].get(f"private_token={query['private_token'][0]}")
        return None

    def _handle(self):
        state = self.state
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        if len(body) != length:
            return  # Cut off mid-body: GitLab never sees a complete request.
        if self.headers.get_all("X-Countersign-Key") != [KEY]:
            return self.reply(403, raw=b"countersign upstream key mismatch\n")
        split = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(split.query)
        if split.path == "/oauth/token/info":
            token = (self.headers.get("Authorization") or "")[len("Bearer "):]
            scopes = state["oauth_scopes"].get(token)
            return self.reply(200, {"scope": scopes}) if scopes else self.reply(401, {"error": "invalid_token"})
        if not split.path.startswith("/api/v4/"):
            state["forwarded"].append((self.command, self.path, self.headers.items(), body))
            if self.path == "/redirect":
                return self.reply(302, extra=[("Location", "/elsewhere")])
            payload = b"upstream:" + hashlib.sha256(body).hexdigest().encode()
            self.send_response(201, "Created")
            self.send_header("Set-Cookie", "a=1")
            self.send_header("Set-Cookie", "b=2")
            self.send_header("Keep-Alive", "timeout=5")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            return self.wfile.write(payload)
        state["api_calls"].append(f"{self.command} {split.path}")
        parts = [urllib.parse.unquote(part) for part in split.path[len("/api/v4/"):].split("/")]
        if parts[0] == "projects" and len(parts) == 2 and parts[1].split(".")[0] in ("import", "remote-import", "remote-import-s3"):
            state["forwarded"].append((self.command, self.path, self.headers.items(), body))
            return self.reply(201, {"id": 77})
        data = json.loads(body) if body.strip()[:1] == b"{" else {}
        found_caller = self.caller(query)
        if found_caller is None:
            return self.reply(401, {"message": "401 Unauthorized"})
        caller, scopes = found_caller
        method = self.command
        if parts == ["user"]:
            return self.reply(200, state["users"][caller])
        if parts == ["personal_access_tokens", "self"]:
            return self.reply(200, {"scopes": scopes, "active": True, "revoked": False}) if scopes else self.reply(403, {"message": "403 Forbidden"})
        if parts == ["application", "statistics"]:
            # Admin-only; an admin token without the admin_mode scope under Admin Mode gets 403.
            allowed = caller == 90 and not self.state["statistics_denied"] and not self.state["service_demoted"]
            if allowed and self.state["demote_after_check"]:
                self.state["service_demoted"] = True  # loses administrator access right after this check
            return self.reply(200, {"projects": "5"}) if allowed else self.reply(403, {"message": "403 Forbidden"})
        if parts == ["user", "preferences"] and method == "PUT":
            username = state["users"][caller]["username"]
            if self.headers.get("Cookie") and self.headers.get("X-CSRF-Token") != f"csrf-{username}":
                return self.reply(401, {"message": "401 Unauthorized"})
            return self.reply(400, {"error": "view_diffs_file_by_file, ... are missing, at least one parameter must be provided"})
        if caller != 90:
            if method == "GET" and parts[0] in ("projects", "groups") and len(parts) == 2:
                return self.reply(404, {"message": "404 Project Not Found"})  # GitLab hides what a caller cannot see.
            return self.reply(403, {"message": "only the service account may call this stub"})
        if parts == ["users"]:
            if query.get("username"):
                wanted = query["username"][0].lower()
                return self.reply(200, [u for u in state["users"].values() if u["username"].lower() == wanted])
            return self.reply(200, [u for u in state["users"].values() if u["is_admin"] and u["state"] == "active"])
        if parts[0] == "users" and len(parts) == 2:
            user = state["users"].get(int(parts[1]))
            return self.reply(200, user) if user else self.reply(404, {"message": "404 User Not Found"})
        kind = {"projects": "project", "groups": "group"}.get(parts[0])
        table = state.get(parts[0])
        if kind and len(parts) == 2:
            if state["service_demoted"] and method == "GET":
                return self.reply(404, {"message": "404 Project Not Found"})  # hidden from a non-admin
            ref = parts[1]
            key = "path_with_namespace" if kind == "project" else "full_path"
            found = next((item for item in table.values() if str(item["id"]) == ref or item[key].lower() == ref.lower()), None)
            if not found:
                return self.reply(404, {"message": "404 Not Found"})
            if method == "GET":
                if state["readback_fails"] and kind == "project":
                    return self.reply(500, {"message": "500 Internal Server Error"})
                return self.reply(200, found)
            if method == "DELETE":
                state["delete_calls"] += 1
                if state["drop_delete_response"]:
                    found["marked_for_deletion_on"] = "2026-12-27"  # accepted, but the answer is lost
                    state["readback_fails"] = state["fail_readback"]
                    self.close_connection = True
                    return
                if state["delete_status"] == 202:
                    found["marked_for_deletion_on"] = "2026-12-27"
                    state["deleted"].append((kind, found["id"]))
                return self.reply(state["delete_status"], {"message": "202 Accepted" if state["delete_status"] == 202 else "boom"})
        if kind and parts[2:] == ["members", "all"] and method == "GET":
            found = [{"id": uid, "username": state["users"][uid]["username"], "state": state["users"][uid]["state"], "access_level": level}
                     for (each, pid, uid), level in sorted(state["members"].items()) if (each, pid) == (kind, int(parts[1]))]
            return self.page(found, query)
        if kind and parts[2:4] == ["members", "all"]:
            level = state["members"].get((kind, int(parts[1]), int(parts[4])))
            return self.reply(200, {"access_level": level}) if level else self.reply(404, {"message": "404 Not found"})
        if parts[:2] == ["projects", "30"] and parts[2:] == ["labels"]:
            if state["labels_fail"]:
                return self.reply(500, {"message": "500 Internal Server Error"})
            if method == "GET":
                return self.reply(200, [{"name": name, "color": color} for name, color in state["labels"] if query.get("search", [""])[0] in name])
            if any(name == data["name"] for name, _ in state["labels"]):
                return self.reply(409, {"message": "Label already exists"})
            state["labels"].append((data["name"], data["color"]))
            return self.reply(201, {"name": data["name"], "color": data["color"]})
        if parts[:2] == ["projects", "30"] and parts[2:3] == ["repository"]:
            rest = parts[2:]
            if rest == ["repository", "commits"] and method == "POST":
                if data["branch"] in state["branches"] or data.get("start_branch") != "main":
                    return self.reply(400, {"message": "A branch called this already exists"})
                state["branches"].add(data["branch"])
                state["commits"].append(data)
                return self.reply(201, {"id": "c0ffee", "short_id": "c0ffee"})
            if rest[:2] == ["repository", "branches"] and method == "DELETE":
                if state["fail_branch_delete"]:
                    return self.reply(500, {"message": "500 Internal Server Error"})
                name = "/".join(rest[2:])
                if name not in state["branches"]:
                    return self.reply(404, {"message": "404 Branch Not Found"})
                state["branches"].discard(name)
                return self.reply(204)
        if kind == "project" and parts[2:3] == ["merge_requests"]:
            self.caller_id = caller
            return self.merge_requests(int(parts[1]), parts[3:], method, data, query)
        return self.reply(404, {"message": f"stub has no route for {method} {split.path}"})

    def merge_requests(self, pid, rest, method, data, query):
        state = self.state
        if not rest and method == "POST":
            if state["reject_assignee"] and data.get("assignee_ids"):
                return self.reply(422, {"message": "assignee cannot be assigned"})
            iid = len([key for key in state["mrs"] if key[0] == pid]) + 1
            mr = {"iid": iid, "project_id": pid, "source_branch": data["source_branch"], "title": data["title"],
                  "description": data["description"], "state": "opened", "author": {"id": 90}, "sha": SHA_D, "labels": [],
                  "assignee_ids": data.get("assignee_ids", []),
                  "web_url": f"http://gitlab.example.com/example-group/requests/-/merge_requests/{iid}"}
            state["mrs"][pid, iid] = mr
            state["unfinished"].add((pid, iid))  # GitLab is still writing it: no diff versions yet
            return self.reply(201, mr)
        if not rest and method == "GET":
            return self.reply(200, [mr for (project, _), mr in state["mrs"].items() if project == pid and mr["state"] == query["state"][0]])
        mr = state["mrs"].get((pid, int(rest[0])))
        if not mr:
            return self.reply(404, {"message": "404 Not found"})
        iid, sub = mr["iid"], rest[1:]
        if not sub and method == "GET":
            if state["mr_readback_fails"]:
                return self.reply(500, {"message": "500 Internal Server Error"})
            state["mr_gets"][pid, iid] = state["mr_gets"].get((pid, iid), 0) + 1
            if state["move_head_on_mr_get"] == state["mr_gets"][pid, iid]:
                mr["sha"] = SHA_B  # a push landed between two reads
            if state["retarget_on_mr_get"] == state["mr_gets"][pid, iid]:
                mr["target_branch"] = "release"  # retargeted to another controlled branch between two reads, same head
            return self.reply(200, mr)
        if not sub and method == "PUT":
            if state["fail_close"]:
                return self.reply(500, {"message": "500 Internal Server Error"})
            if data.get("state_event") == "close":
                mr["state"], mr["closed_by"] = "closed", {"id": self.caller_id}
            if data.get("add_labels"):
                if state["labels_fail"] or data["add_labels"] not in [name for name, _ in state["labels"]]:
                    return self.reply(400, {"message": "label not found"})
                mr["labels"] = sorted(set(mr.get("labels", [])) | {data["add_labels"]})
            return self.reply(200, mr)
        if sub == ["approvals"]:
            if state["approvals_not_ready"] and (pid, iid) in state["unfinished"]:
                state["unfinished"].discard((pid, iid))  # ready from the next read on
                return self.reply(500, {"message": "500 Internal Server Error"})
            if state["close_on_count"]:
                mr["state"] = "closed"  # An admin closes the request while it is being counted.
            approved_by = []
            for entry in state["approvals"].get((pid, iid), []):
                user_id, when = entry if isinstance(entry, tuple) else (entry, FRESH)
                user = state["users"].get(user_id, {"id": user_id})
                approved_by.append({"user": {"id": user_id, "username": user.get("username"), "name": user.get("name"),
                                             "state": user.get("state")}, "approved_at": when})
            return self.reply(200, {"approved": bool(approved_by), "approved_by": approved_by})
        if sub == ["versions"] and method == "GET":
            return self.reply(200, list(reversed(state["versions"].get((pid, iid), []))))
        if sub == ["notes"] and method == "GET":
            notes = [{"id": index, "body": entry[2], "author": {"id": entry[3] if len(entry) > 3 else 90}}
                     for index, entry in enumerate(state["notes"], 1) if entry[:2] == (pid, iid)]
            return self.page(notes if query.get("sort") == ["asc"] else list(reversed(notes)), query)
        if len(sub) == 2 and sub[0] == "notes" and method == "PUT":
            entry = state["notes"][int(sub[1]) - 1]
            if entry[:2] != (pid, iid):
                return self.reply(404, {"message": "404 Note Not Found"})
            state["notes"][int(sub[1]) - 1] = (pid, iid, data["body"]) + entry[3:]
            state["note_edits"].append((pid, iid, int(sub[1])))
            return self.reply(200, {"id": int(sub[1])})
        if sub == ["notes"] and method == "POST":
            if state["fail_notes_from"] is not None and len(state["notes"]) >= state["fail_notes_from"]:
                return self.reply(500, {"message": "500 Internal Server Error"})
            state["notes"].append((pid, iid, data["body"]))
            return self.reply(201, {"id": len(state["notes"])})
        if sub == ["merge"] and method == "PUT":
            noted = len([note for note in state["notes"] if note[:2] == (pid, iid)])
            state["merge_calls"].append((pid, iid, data, noted))
            if state["move_head_on_merge"]:
                mr["sha"] = SHA_B
            if data.get("sha") != mr["sha"]:
                return self.reply(409, {"message": f"SHA does not match HEAD of source branch: {mr['sha']}"})
            pipeline = (mr.get("head_pipeline") or {}).get("status")
            if mr.get("must_succeed") and pipeline != "success":
                if data.get("auto_merge") and pipeline in ("running", "pending"):
                    mr["merge_when_pipeline_succeeds"] = True
                    mr["merge_user"] = {"id": 90, "username": "countersign-bot"}
                    return self.reply(200, mr)
                return self.reply(405, {"message": "405 Method Not Allowed"})
            mr.update({"state": "merged", "merge_commit_sha": SHA_M, "merge_user": {"id": 90, "username": "countersign-bot"},
                       "merge_commit_message": data.get("merge_commit_message")})
            if state["drop_merge_response"]:
                state["mr_readback_fails"] = state["fail_readback"]
                self.close_connection = True  # merged, but the answer is lost
                return
            return self.reply(200, mr)
        if sub == ["cancel_auto_merge"] and method == "POST":
            if state["cancel_refused"] or not mr.get("merge_when_pipeline_succeeds"):
                return self.reply(409, {"message": "Can't cancel the automatic merge"})
            mr["merge_when_pipeline_succeeds"] = False
            state["cancelled"].append((pid, iid))
            return self.reply(201, mr)
        return self.reply(404, {"message": f"stub has no route for {method} merge_requests/{iid}/{'/'.join(sub)}"})

    do_GET = do_POST = do_DELETE = do_PUT = _handle


MERGE_RULE = '''[[rule]]
action = "merge"
groups = ["example-group/controlled"]
branches = ["main", "release"]
rosters = [
  { name = "first", votes = 1, members = ["carol", "dev1", "dev2", "both", "dev3"] },
  { name = "second", votes = 1, members = ["qa1", "both"] },
]
'''
SUB_RULE = '''[[rule]]
action = "merge"
groups = ["example-group/controlled/sub"]
branches = ["main"]
rosters = [{ name = "负责人", votes = 1, members = ["@maintainer"] }]
'''
# Rules files per service variant: the number is the votes a delete needs from administrators.
RULES = {1: delete_rule(1), 2: delete_rule(2), "merge": delete_rule(2) + "\n" + MERGE_RULE, "mergeonly": MERGE_RULE,
         "multi": MERGE_RULE + "\n" + SUB_RULE, "named": delete_rule(1, name="数据管理员", members='["carol", "alice"]'),
         "strict": MERGE_RULE.replace('name = "second", votes = 1', 'name = "second", votes = 2')}


class Service(unittest.TestCase):
    clock = time.time_ns()

    @classmethod
    def setUpClass(cls):
        cls.gitlab = ThreadingHTTPServer(("127.0.0.1", 0), StubGitLab)
        threading.Thread(target=cls.gitlab.serve_forever, daemon=True).start()
        cls.secrets = tempfile.TemporaryDirectory()
        cls.token_file = os.path.join(cls.secrets.name, "token")
        cls.key_file = os.path.join(cls.secrets.name, "upstream-key")
        cls.rules_files = {name: os.path.join(cls.secrets.name, f"rules-{name}.toml") for name in RULES}
        cls.state_files = {name: os.path.join(cls.secrets.name, f"controlled-{name}") for name in RULES}
        StubGitLab.state = copy.deepcopy(BASE_STATE)
        cls.write_file(cls.token_file, "svc-token\n")
        cls.write_file(cls.key_file, KEY + "\n")
        cls.servers, cls.hooks = {}, {}
        with contextlib.redirect_stderr(io.StringIO()):  # the rules are echoed when loaded
            for name, text in RULES.items():
                cls.write_file(cls.rules_files[name], text)
                config = dc.load_config(dict(cls.environment(), COUNTERSIGN_RULES_FILE=cls.rules_files[name],
                                             COUNTERSIGN_STATE_FILE=cls.state_files[name]))
                engine = dc.Engine(config, dc.GitLab(config.upstream, config.token_file, config.key_file))
                server, hooks = dc.make_servers(engine, "127.0.0.1", 0, 0)
                for each in (server, hooks):
                    threading.Thread(target=each.serve_forever, daemon=True).start()
                cls.servers[name], cls.hooks[name] = server, hooks

    @classmethod
    def environment(cls):
        return {"COUNTERSIGN_REQUESTS_PROJECT": "example-group/requests", "COUNTERSIGN_TOKEN_FILE": cls.token_file,
                "COUNTERSIGN_UPSTREAM_KEY_FILE": cls.key_file, "COUNTERSIGN_GITLAB_URL": f"http://127.0.0.1:{cls.gitlab.server_address[1]}"}

    @classmethod
    def tearDownClass(cls):
        for server in list(cls.servers.values()) + list(cls.hooks.values()) + [cls.gitlab]:
            server.shutdown()
            server.server_close()
        cls.secrets.cleanup()

    @classmethod
    def write_file(cls, path, value):
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(value)
        cls.clock += 1_000_000_000  # a visibly later mtime, whatever the filesystem's resolution
        os.utime(path, ns=(cls.clock, cls.clock))

    def write_secret(self, path, value):
        self.write_file(path, value)

    def setUp(self):
        StubGitLab.state = self.state = copy.deepcopy(BASE_STATE)
        self.write_secret(self.token_file, "svc-token\n")
        self.write_secret(self.key_file, KEY + "\n")
        for server in self.servers.values():
            server.engine._service = (None, None)
            server.engine.deletions._project = None
        self.log = io.StringIO()
        self.redirect = contextlib.redirect_stderr(self.log)
        self.redirect.__enter__()

    def tearDown(self):
        self.redirect.__exit__(None, None, None)

    def send(self, method, path, body=b"", required=2, header_list=(), port=None):
        port = port or self.servers[required].server_address[1]
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        connection.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
        connection.putheader("Host", "gitlab.example.com")
        connection.putheader("X-Real-IP", "203.0.113.7")
        for name, value in header_list:
            connection.putheader(name, value)
        connection.putheader("Content-Length", str(len(body)))
        connection.endheaders()
        try:
            connection.send(body)
        except OSError:
            pass  # The service may answer and close before reading a refused body.
        response = connection.getresponse()
        result = (response.status, response.getheaders(), response.read())
        connection.close()
        return result

    def web_delete(self, path, who="carol", required=2, csrf=None, extra=b""):
        token = f"csrf-{who}" if csrf is None else csrf
        return self.send("POST", path, b"_method=delete&authenticity_token=" + token.encode() + extra, required, [
            ("Content-Type", "application/x-www-form-urlencoded"), ("Cookie", f"_gitlab_session={who}"),
            ("Accept", "text/html,application/xhtml+xml")])

    def hook(self, iid, action="approved", project_id=30, required=2, **attributes):
        payload = {"object_kind": "merge_request", "project": {"id": project_id},
                   "object_attributes": dict({"iid": iid, "action": action}, **attributes)}
        status = self.send("POST", "/hook", json.dumps(payload).encode(), header_list=[("Content-Type", "application/json")],
                           port=self.hooks[required].server_address[1])[0]
        self.assertEqual(status, 202)
        self.hooks[required].queue.join()

    def location(self, response_headers):
        return dict((name.lower(), value) for name, value in response_headers).get("location")

    def request(self, iid=1):
        return self.state["mrs"][30, iid]

    # The rules file ---------------------------------------------------------
    def engine_with(self, text, **env):
        path = os.path.join(self.secrets.name, "probe.toml")
        self.write_file(path, text)
        config = dc.load_config(dict(self.environment(), COUNTERSIGN_RULES_FILE=path, **dict({"COUNTERSIGN_STATE_FILE": path + ".controlled"}, **env)))
        return dc.Engine(config, dc.GitLab(config.upstream, config.token_file, config.key_file))

    def controlled(self, name):
        with open(self.state_files[name], encoding="utf-8") as handle:
            return handle.read()

    def test_the_controlled_branches_are_published_for_the_hook(self):
        self.assertEqual(self.controlled("merge"), "bot user-90\nexample-group/controlled main\nexample-group/controlled release\n")
        self.assertEqual(self.controlled("multi"), "bot user-90\nexample-group/controlled main\nexample-group/controlled release\n"
                                                  "example-group/controlled/sub main\n")
        for name in (1, 2, "named"):  # no merge rule: the service account alone, which controls nothing
            self.assertEqual(self.controlled(name), "bot user-90\n", name)
        self.assertFalse(any(path.endswith(".tmp") for path in os.listdir(self.secrets.name)))  # written whole, then renamed

    def test_loaded_rules_are_echoed(self):
        self.assertEqual(self.servers["merge"].engine.rules.describe(), [
            "rule 1: delete: rosters 管理员 needs 2 of @admin",
            "rule 2: merge: groups example-group/controlled; branches main, release; rosters first needs 1 of 5 users; second needs 1 of 2 users"])
        self.assertEqual(self.servers["multi"].engine.rules.describe()[1],
                         "rule 2: merge: groups example-group/controlled/sub; branches main; rosters 负责人 needs 1 of @maintainer")
        engine = self.engine_with(RULES["named"])
        self.assertIn("rules loaded from", self.log.getvalue())
        self.assertIn("rule 1: delete: rosters 数据管理员 needs 1 of 2 users", self.log.getvalue())
        self.assertEqual(engine.rules.delete.rosters[0].ids, {4: "carol", 2: "alice"})

    def test_a_token_file_with_more_than_one_line_refuses_to_start_without_showing_the_token(self):
        self.write_secret(self.token_file, "line-one-secret\nline-two-secret\n")
        with self.assertRaisesRegex(dc.ConfigError, "the token file must hold one line") as caught:
            self.engine_with(merge_rule())
        self.assertNotIn("secret", str(caught.exception))
        path = os.path.join(self.secrets.name, "startup.toml")
        self.write_file(path, merge_rule())
        env = dict(os.environ, **self.environment(), COUNTERSIGN_RULES_FILE=path, COUNTERSIGN_STATE_FILE=os.path.join(self.secrets.name, "startup-controlled"))
        run = subprocess.run([sys.executable, "-I", sys.argv[1]], env=env, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("the token file must hold one line", run.stderr)
        for secret in ("line-one-secret", "line-two-secret"):
            self.assertNotIn(secret, run.stderr + run.stdout + self.log.getvalue())
        self.write_secret(self.token_file, "svc-token\n")  # a trailing newline alone is fine
        self.assertEqual(len(self.engine_with(merge_rule()).rules.merges), 1)

    def test_the_service_refuses_to_start_on_a_bad_file_or_an_unwritable_list(self):
        with self.assertRaisesRegex(dc.ConfigError, "holds no rule"):
            self.engine_with("")
        with self.assertRaisesRegex(dc.ConfigError, "holds no rule"):
            self.engine_with("# nothing yet\n")
        with self.assertRaisesRegex(dc.ConfigError, "cannot write the controlled branch list .*nowhere/controlled"):
            self.engine_with(merge_rule(), COUNTERSIGN_STATE_FILE=os.path.join(self.secrets.name, "nowhere", "controlled"))
        # The process itself: exit status 2, nothing listening.
        for text, state_file, reason in (("rosters = [", None, "not valid TOML"), ("", None, "holds no rule"),
                                         (merge_rule(), os.path.join(self.secrets.name, "nowhere", "controlled"), "cannot write the controlled branch list")):
            path = os.path.join(self.secrets.name, "startup.toml")
            self.write_file(path, text)
            env = dict(os.environ, **self.environment(), COUNTERSIGN_RULES_FILE=path,
                       COUNTERSIGN_STATE_FILE=state_file or os.path.join(self.secrets.name, "startup-controlled"))
            run = subprocess.run([sys.executable, "-I", sys.argv[1]], env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 2, run.stderr)
            self.assertIn("configuration error: ", run.stderr)
            self.assertIn(reason, run.stderr)
            self.assertNotIn("listening", run.stderr)

    def test_rules_must_name_accounts_and_groups_gitlab_knows(self):
        for members, reason in ((["nobody"], "user nobody does not exist"), (["dave"], "user dave is blocked"),
                                (["group_50_bot"], "user group_50_bot is a bot account"), (["countersign-bot"], "user countersign-bot is the service account")):
            with self.assertRaisesRegex(dc.ConfigError, reason):
                self.engine_with(merge_rule(rosters=f'[{{ name = "r", votes = 1, members = {json.dumps(members)} }}]'))
        with self.assertRaisesRegex(dc.ConfigError, "rule 1: group example-group/nowhere does not exist"):
            self.engine_with(merge_rule(groups='["example-group/nowhere"]'))
        with self.assertRaisesRegex(dc.ConfigError, "a delete rule needs COUNTERSIGN_REQUESTS_PROJECT"):
            self.engine_with(delete_rule(1), COUNTERSIGN_REQUESTS_PROJECT="")
        with self.assertRaisesRegex(dc.ConfigError, "cannot read .*missing.toml"):
            config = dc.load_config(dict(self.environment(), COUNTERSIGN_RULES_FILE=os.path.join(self.secrets.name, "missing.toml")))
            dc.Engine(config, dc.GitLab(config.upstream, config.token_file, config.key_file))
        # Names are matched the way GitLab does, whatever the case; the group path is kept as GitLab spells it.
        engine = self.engine_with(merge_rule(groups='["Example-Group/Controlled"]', rosters='[{ name = "r", votes = 1, members = ["Alice"] }]'))
        rule = engine.rules.merges[0]
        self.assertEqual((rule.groups, rule.rosters[0].ids), (["example-group/controlled"], {2: "alice"}))
        # GitLab not answering is not a configuration error: the service waits and tries again.
        self.write_secret(self.token_file, "")
        with self.assertRaises(dc.GitLabError):
            self.engine_with(merge_rule())
        self.assertEqual((self.state["mrs"], self.state["forwarded"], self.state["deleted"]), ({}, [], []))

    # Deletions --------------------------------------------------------------
    def test_owner_delete_becomes_a_merge_request(self):
        status, response_headers, _ = self.web_delete("/example-group/app")
        self.assertEqual(status, 303)
        self.assertEqual(self.location(response_headers), "http://gitlab.example.com/example-group/requests/-/merge_requests/1")
        mr = self.request()
        self.assertRegex(mr["source_branch"], r"^delete/project-10/u-4-[0-9]+$")
        self.assertIn(mr["source_branch"], self.state["branches"])
        self.assertEqual(mr["title"], "删除工程：example-group/app")
        self.assertIn("@carol 申请删除工程 `example-group/app`（ID 10）", mr["description"])
        self.assertIn("- 需要的签字：管理员 2 票。", mr["description"])
        self.assertIn("请审批：@root @alice @bob", mr["description"])
        self.assertNotIn("countersign-bot", mr["description"])
        self.assertNotIn("已计 1 票", mr["description"])
        self.assertEqual(mr["assignee_ids"], [4])
        # The branch carries one commit so that GitLab shows the Approve button.
        commit = self.state["commits"][0]
        self.assertEqual((commit["branch"], commit["start_branch"], commit["commit_message"]),
                         (mr["source_branch"], "main", "删除工程：example-group/app"))
        action = commit["actions"][0]
        self.assertEqual(action["action"], "create")
        self.assertRegex(action["file_path"], r"^requests/project-10-u-4-[0-9]+\.md$")
        self.assertEqual(action["content"].rstrip("\n"), mr["description"])
        self.assertEqual((self.state["deleted"], self.state["forwarded"]), ([], []))

    def test_a_request_gitlab_is_still_writing_is_counted_by_the_next_event(self):
        # Right after the request is created GitLab has not written its diff versions, and
        # may not answer for its approvals yet. The request is there; counting it waits.
        self.state["approvals_not_ready"] = True
        status, response_headers, _ = self.web_delete("/example-group/app", who="alice")
        self.assertEqual(status, 303)
        self.assertTrue(self.location(response_headers).endswith("/merge_requests/1"))
        self.assertEqual((len(self.state["mrs"]), self.request()["state"], self.state["deleted"]), (1, "opened", []))
        self.assertIn("WARN project 10: !1 cannot be counted yet (GET projects/30/merge_requests/1/approvals returned 500); the next event recounts",
                      self.log.getvalue())
        self.assertNotIn("ERROR", self.log.getvalue())
        status, _, body = self.send("DELETE", "/api/v4/projects/10", header_list=[("PRIVATE-TOKEN", "carol-pat")])
        self.assertEqual(status, 403)
        self.assertIn("删除需要凑够签字（管理员 1/2）", json.loads(body)["message"])  # counted now, no versions needed
        self.state["approvals"][30, 1] = [3]
        self.hook(1)
        self.assertEqual((self.state["deleted"], self.request()["state"]), ([("project", 10)], "closed"))
        self.assertIn("| 管理员 | alice @alice | 发起人 |\n| 管理员 | bob @bob |", self.state["notes"][0][2])
        self.assertFalse(any(call.endswith("/versions") for call in self.state["api_calls"]))  # a request's approvals are always fresh

    def test_a_second_deletion_reuses_the_open_request(self):
        self.web_delete("/example-group/app")
        status, response_headers, _ = self.web_delete("/example-group/app", who="alice")
        self.assertEqual((status, len(self.state["mrs"])), (303, 1))
        self.assertTrue(self.location(response_headers).endswith("/merge_requests/1"))

    def test_normal_users_need_two_admins(self):
        self.web_delete("/example-group/app")
        self.state["approvals"][30, 1] = [4, 2]  # carol herself is in no roster
        self.hook(1)
        self.assertEqual(self.state["deleted"], [])
        self.state["approvals"][30, 1] = [4, 2, 5]  # a blocked admin does not count
        self.hook(1)
        self.assertEqual(self.state["deleted"], [])
        self.state["approvals"][30, 1] = [4, 2, 3]
        self.hook(1)
        self.assertEqual(self.state["deleted"], [("project", 10)])
        mr = self.request()
        self.assertEqual(mr["state"], "closed")
        self.assertNotIn(mr["source_branch"], self.state["branches"])
        # The record is written before the deletion is sent; the outcome follows it.
        self.assertEqual(self.state["notes"], [
            (30, 1, "会签已凑齐，正在删除工程 `example-group/app`（ID 10）。\n\n| 名册 | 签字人 | 签字时间 |\n| --- | --- | --- |\n"
                    "| 管理员 | alice @alice | 2026-11-29 02:00:00 +00:00 |\n| 管理员 | bob @bob | 2026-11-29 02:00:00 +00:00 |"),
            (30, 1, "已删除工程 `example-group/app`，签字人：管理员 @alice、@bob。工程已进入回收站，保留期内管理员可以在回收站恢复。")])
        self.assertIn("EXECUTED project 10 example-group/app for !1 approved by 2,3", self.log.getvalue())
        self.assertEqual((mr["labels"], self.state["labels"]), (["已删除"], [("已删除", "#6e49cb")]))
        self.hook(1, action="update")  # a later event on the executed request adds nothing
        self.assertEqual((mr["labels"], len(self.state["labels"])), (["已删除"], 1))

    def test_an_admin_initiator_counts_as_one_vote(self):
        self.web_delete("/example-group/app", who="alice")
        mr = self.request()
        self.assertIn("- 需要的签字：管理员 2 票。发起人已计 1 票。", mr["description"])
        self.assertIn("请审批：@root @bob", mr["description"])
        self.state["approvals"][30, 1] = [2]  # approving her own request adds nothing
        self.hook(1)
        self.assertEqual(self.state["deleted"], [])
        self.state["approvals"][30, 1] = [2, 1]
        self.hook(1)
        self.assertEqual(self.state["deleted"], [("project", 10)])
        self.assertIn("| 管理员 | alice @alice | 发起人 |\n| 管理员 | root @root | 2026-11-29 02:00:00 +00:00 |", self.state["notes"][0][2])
        self.assertIn("签字人：管理员 @alice（发起人）、@root。", self.state["notes"][1][2])

    def test_a_delete_roster_may_name_people_who_are_not_administrators(self):
        status, _, _ = self.web_delete("/example-group/app", required="named")  # carol is named: her request counts as her vote
        self.assertEqual((status, self.state["deleted"]), (303, [("project", 10)]))
        mr = self.request()
        self.assertIn("- 需要的签字：数据管理员 1 票。发起人已计 1 票。", mr["description"])
        self.assertIn("请审批：@alice", mr["description"])
        self.assertNotIn("@root", mr["description"])
        self.assertIn("| 数据管理员 | Carol @carol | 发起人 |", self.state["notes"][0][2])
        self.assertIn("签字人：数据管理员 @carol（发起人）。", self.state["notes"][1][2])
        # bob is an administrator, but the roster does not name him.
        status, _, _ = self.web_delete("/groups/example-group/team", who="bob", required="named")
        self.assertEqual((status, len(self.state["deleted"])), (303, 1))
        self.assertIn("请审批：@carol @alice", self.request(2)["description"])
        self.state["approvals"][30, 2] = [3, 1]
        self.hook(2, required="named")
        self.assertEqual(len(self.state["deleted"]), 1)
        self.state["approvals"][30, 2] = [3, 1, 2]
        self.hook(2, required="named")
        self.assertEqual(self.state["deleted"][-1], ("group", 21))
        self.assertIn("签字人：数据管理员 @alice。", self.state["notes"][-1][2])

    def test_threshold_one_lets_an_admin_delete_at_once(self):
        status, _, body = self.send("DELETE", "/api/v4/projects/example-group%2Fapp", required=1,
                                    header_list=[("PRIVATE-TOKEN", "alice-pat")])
        self.assertEqual((status, json.loads(body)), (202, {"message": "202 Accepted"}))
        self.assertEqual(self.state["deleted"], [("project", 10)])
        self.assertEqual(self.request()["state"], "closed")
        status, response_headers, _ = self.web_delete("/groups/example-group/team", who="alice", required=1)
        self.assertEqual((status, self.state["deleted"][-1]), (303, ("group", 21)))
        self.assertTrue(self.location(response_headers).endswith("/merge_requests/2"))

    def test_api_and_script_deletions_get_json(self):
        cases = [("DELETE", "/api/v4/projects/10", [("PRIVATE-TOKEN", "carol-pat")]),
                 ("POST", "/api/v4/projects/10?private_token=bob-pat", [("Content-Type", "application/x-www-form-urlencoded")]),
                 ("DELETE", "/example-group/app", [("Authorization", "Bearer bob-oauth"), ("Accept", "application/json")]),
                 ("DELETE", "/api/v4/projects/10", [("Cookie", "_gitlab_session=carol"), ("X-CSRF-Token", "csrf-carol")])]
        for method, path, header_list in cases:
            body = b"_method=delete" if method == "POST" else b""
            status, _, response = self.send(method, path, body, header_list=header_list)
            message = json.loads(response)["message"]
            self.assertEqual(status, 403, path)
            self.assertIn("已转为删除申请：http://gitlab.example.com/example-group/requests/-/merge_requests/1", message)
        self.assertIn("删除需要凑够签字（管理员 0/2）", message)  # the request's initiator is carol, who is in no roster
        self.assertEqual(len(self.state["mrs"]), 1)
        self.assertEqual(self.state["deleted"], [])

    def test_encoded_api_separators_are_still_deletions(self):
        # An encoded "/" outside the id used to make the API path unrecognizable, so the
        # request was forwarded and GitLab's router deleted the project anyway.
        for path in ("/api/v4%2Fprojects/10", "/api/v4/projects%2F10", "/api%2Fv4/projects/example-group%2Fapp", "/api/v4%2fprojects%2f10"):
            status, _, response = self.send("DELETE", path, header_list=[("PRIVATE-TOKEN", "carol-pat")])
            self.assertEqual(status, 403, path)
            self.assertIn("已转为删除申请", json.loads(response)["message"])
        self.assertEqual((len(self.state["mrs"]), self.state["forwarded"], self.state["deleted"]), (1, [], []))

    def test_credentials_are_checked_like_gitlab(self):
        refused = [
            self.web_delete("/example-group/app", csrf="csrf-forged"),  # session without a valid CSRF token
            self.web_delete("/example-group/app", csrf=""),
            self.send("DELETE", "/api/v4/projects/10", header_list=[("Cookie", "_gitlab_session=carol")]),
            self.send("DELETE", "/api/v4/projects/10", header_list=[("PRIVATE-TOKEN", "carol-read")]),  # read_api only
            self.send("DELETE", "/api/v4/projects/10", header_list=[("Authorization", "Bearer carol-oauth-read")]),
            self.send("DELETE", "/api/v4/projects/10", header_list=[("Job-Token", "job"), ("PRIVATE-TOKEN", "carol-pat")]),
            self.send("DELETE", "/api/v4/projects/10?job_token=job"),
            self.send("DELETE", "/api/v4/projects/10"),
        ]
        self.assertEqual([status for status, _, _ in refused], [401] * len(refused))
        self.assertEqual((self.state["mrs"], self.state["forwarded"]), ({}, []))

    def test_admin_area_hard_delete_becomes_a_request(self):
        status, _, _ = self.web_delete("/admin/projects/example-group/app", who="alice")
        self.assertEqual(status, 303)
        self.assertRegex(self.request()["source_branch"], r"^delete/project-10/u-2-")
        self.assertEqual(self.state["forwarded"], [])

    def test_personal_projects_and_format_suffixes_are_controlled(self):
        self.assertEqual(self.web_delete("/carol/sandbox")[0], 303)
        self.assertRegex(self.request(1)["source_branch"], r"^delete/project-12/u-4-")
        self.assertEqual(self.web_delete("/example-group/app.atom!")[0], 303)
        self.assertRegex(self.request(2)["source_branch"], r"^delete/project-10/u-4-")

    def test_refusals(self):
        status, _, page = self.web_delete("/example-group/team/lib")  # carol is only a Developer
        self.assertEqual((status, b"404 Not Found" in page), (404, True))
        status, response_headers, page = self.web_delete("/example-group/old", who="alice")
        self.assertEqual(status, 403)
        self.assertIn("已在回收站", page.decode())
        self.assertIn("default-src 'none'", dict(response_headers)["Content-Security-Policy"])
        self.assertEqual((self.state["mrs"], self.state["forwarded"], self.state["deleted"]), ({}, [], []))

    def test_page_escapes_the_message(self):
        self.state["projects"][14] = {"id": 14, "path_with_namespace": "example-group/<b>x", "namespace": {"kind": "group"},
                                      "marked_for_deletion_on": "2026-12-01"}
        page = self.web_delete("/example-group/%3Cb%3Ex", who="alice")[2].decode()
        self.assertNotIn("<b>x", page)
        self.assertIn("&lt;b&gt;x", page)

    def test_other_delete_routes_are_forwarded(self):
        status, _, _ = self.send("DELETE", "/example-group/app/notes/5", header_list=[("PRIVATE-TOKEN", "carol-pat")])
        self.assertEqual(status, 201)
        self.assertEqual([entry[:2] for entry in self.state["forwarded"]], [("DELETE", "/example-group/app/notes/5")])
        self.assertEqual(self.state["mrs"], {})

    def test_imports_may_not_overwrite_a_project(self):
        form = [("Content-Type", "application/x-www-form-urlencoded"), ("PRIVATE-TOKEN", "carol-pat")]
        for path, body, header_list in (("/api/v4/projects/import?overwrite=true", b"path=app", form),
                                        ("/api/v4/projects/import.json?overwrite=true", b"path=app", form),
                                        ("/api/v4/projects/import", b"path=app&overwrite=1", form),
                                        ("/api/v4/projects/remote-import", b'{"path": "app", "overwrite": true}',
                                         [("Content-Type", "application/json")])):
            status, _, response = self.send("POST", path, body, header_list=header_list)
            self.assertEqual(status, 403, path)
            self.assertIn("导入不能覆盖已有工程", json.loads(response)["message"])
        status, _, _ = self.send("POST", "/api/v4/projects/import", b"path=app&overwrite=false", header_list=form)
        self.assertEqual((status, len(self.state["forwarded"])), (201, 1))
        status, _, _ = self.send("POST", "/api/v4/projects/import.json", b"path=app", header_list=form)
        self.assertEqual((status, len(self.state["forwarded"])), (201, 2))
        archive = bytes(range(256)) * (12 * 4096)
        upload = multipart(b"up", (b'Content-Disposition: form-data; name="file"; filename="export.tar.gz"', archive),
                           (b'Content-Disposition: form-data; name="overwrite"', b"true"))
        status = self.send("POST", "/api/v4/projects/import", upload,
                           header_list=[("Content-Type", "multipart/form-data; boundary=up")])[0]
        self.assertEqual((status, len(self.state["forwarded"])), (413, 2))
        upload = multipart(b"up", (b'Content-Disposition: form-data; name="file"; filename="export.tar.gz"', archive))
        status = self.send("POST", "/api/v4/projects/import", upload,
                           header_list=[("Content-Type", "multipart/form-data; boundary=up")])[0]
        self.assertEqual((status, len(self.state["forwarded"])), (201, 3))
        big_json = b'{"path": "x", "pad": "' + b"x" * (dc.MAX_INSPECTED_BODY + 1) + b'"}'
        self.assertEqual(self.send("POST", "/api/v4/projects/remote-import", big_json,
                                   header_list=[("Content-Type", "application/json")])[0], 413)

    def test_normal_posts_are_forwarded_intact(self):
        settings = b"_method=patch&project%5Bname%5D=app"
        status, _, body = self.send("POST", "/example-group/app", settings, header_list=[("Content-Type", "application/x-www-form-urlencoded")])
        self.assertEqual((status, body), (201, b"upstream:" + hashlib.sha256(settings).hexdigest().encode()))
        self.assertEqual(self.state["forwarded"][0][3], settings)
        self.assertEqual(self.log.getvalue(), "")

    def test_without_a_delete_rule_everything_is_forwarded(self):
        status, _, _ = self.web_delete("/example-group/app", required="mergeonly")
        self.assertEqual((status, self.state["forwarded"][-1][:2]), (201, ("POST", "/example-group/app")))
        self.assertEqual((len(self.state["forwarded"]), self.state["mrs"], self.log.getvalue()), (1, {}, ""))

    def test_upstream_key_is_added_and_never_taken_from_clients(self):
        self.send("POST", "/example-group/app/-/issues", b"x=1", header_list=[("X-Countersign-Key", "client-guess")])
        sent = self.state["forwarded"][0][2]
        self.assertEqual([value for name, value in sent if name.lower() == "x-countersign-key"], [KEY])
        self.write_secret(self.key_file, "short")
        self.assertEqual(self.send("POST", "/example-group/app/-/issues", b"x=1")[0], 502)
        self.assertEqual(self.web_delete("/example-group/app")[0], 503)
        self.write_secret(self.key_file, "m" * 40)  # does not match gitlab.rb
        status, _, page = self.web_delete("/example-group/app")
        self.assertEqual(status, 503)
        self.assertIn("refused the upstream key", page.decode())
        self.assertEqual(self.state["mrs"], {})

    def test_the_service_token_needs_administrator_access(self):
        for token, reason in (("carol-pat", "must belong to an administrator"),
                              ("admin-mode-token", "admin_mode scope")):
            self.write_secret(self.token_file, token)
            status, _, page = self.web_delete("/example-group/app")
            self.assertEqual(status, 503, token)
            self.assertIn(reason, page.decode())
            # An unresolved target is not forwarded either: without full visibility it proves nothing.
            status = self.send("DELETE", "/example-group/hidden-project", header_list=[("PRIVATE-TOKEN", "carol-pat")])[0]
            self.assertEqual(status, 503, token)
        self.assertEqual((self.state["mrs"], self.state["forwarded"], self.state["deleted"]), ({}, [], []))

    def test_a_request_closed_while_counting_is_not_executed(self):
        self.web_delete("/example-group/app")
        self.state["approvals"][30, 1] = [2, 3]
        self.state["close_on_count"] = True
        self.hook(1)
        self.assertEqual(self.state["deleted"], [])
        self.assertIn("SKIP project 10: !1 was closed while it was being counted", self.log.getvalue())
        self.assertEqual(self.request()["labels"], ["已拒绝"])

    def test_a_request_deletes_at_most_once(self):
        # The outcome note fails, an admin restores the project, then another event arrives.
        self.state["fail_notes_from"] = 1  # the record is written, the outcome note is not
        status, _, body = self.send("DELETE", "/api/v4/projects/10", required=1, header_list=[("PRIVATE-TOKEN", "alice-pat")])
        self.assertEqual((status, json.loads(body)), (202, {"message": "202 Accepted"}))
        self.assertEqual((self.state["deleted"], self.request()["state"]), ([("project", 10)], "closed"))
        self.assertEqual(len(self.state["notes"]), 1)
        self.assertIn("could not note the outcome on !1", self.log.getvalue())
        self.state["fail_notes_from"] = None
        del self.state["projects"][10]["marked_for_deletion_on"]  # restored from the recycle bin
        self.hook(1, action="update", required=1)
        self.assertEqual(self.state["delete_calls"], 1)
        self.assertNotIn("marked_for_deletion_on", self.state["projects"][10])

    def test_nothing_is_deleted_when_the_record_cannot_be_written(self):
        self.state["fail_notes_from"] = 0
        status = self.send("DELETE", "/api/v4/projects/10", required=1, header_list=[("PRIVATE-TOKEN", "alice-pat")])[0]
        mr = self.request()
        self.assertEqual((status, self.state["delete_calls"], mr["state"]), (503, 0, "closed"))
        self.assertNotIn(mr["source_branch"], self.state["branches"])
        self.assertIn("NOT EXECUTED project 10 for !1: the record could not be written", self.log.getvalue())

    def test_nothing_is_deleted_when_the_request_cannot_be_closed(self):
        self.state["fail_close"] = True
        status = self.send("DELETE", "/api/v4/projects/10", required=1, header_list=[("PRIVATE-TOKEN", "alice-pat")])[0]
        self.assertEqual((status, self.state["delete_calls"], self.request()["state"]), (503, 0, "opened"))

    def test_a_request_is_retired_before_anything_is_deleted(self):
        # GitLab refuses to reopen a merge request without its source branch, so the
        # target is only deleted once the request is closed and its branch is gone.
        self.state["fail_branch_delete"] = True
        status = self.send("DELETE", "/api/v4/projects/10", required=1, header_list=[("PRIVATE-TOKEN", "alice-pat")])[0]
        mr = self.request()
        self.assertEqual((status, self.state["delete_calls"], mr["state"]), (503, 0, "closed"))
        self.assertIn(mr["source_branch"], self.state["branches"])
        self.assertIn("未执行删除：清理申请分支失败", self.state["notes"][0][2])
        # With the branch still there the request can be reopened; it then runs once.
        self.state["fail_branch_delete"] = False
        mr["state"] = "opened"
        self.hook(1, action="reopen", required=1)
        self.assertEqual((self.state["delete_calls"], mr["state"]), (1, "closed"))
        self.assertNotIn(mr["source_branch"], self.state["branches"])

    def test_a_lost_delete_answer_is_confirmed_by_reading_back(self):
        self.state["drop_delete_response"] = True
        status, _, body = self.send("DELETE", "/api/v4/projects/10", required=1, header_list=[("PRIVATE-TOKEN", "alice-pat")])
        self.assertEqual((status, json.loads(body)), (202, {"message": "202 Accepted"}))
        self.assertIn("EXECUTED project 10 example-group/app for !1 approved by 2 (answer lost, confirmed by reading back", self.log.getvalue())
        self.assertIn("已删除工程 `example-group/app`", self.state["notes"][1][2])

    def test_a_lost_delete_answer_without_a_readback_is_reported_as_unknown(self):
        self.state["drop_delete_response"] = self.state["fail_readback"] = True
        status, _, body = self.send("DELETE", "/api/v4/projects/10", required=1, header_list=[("PRIVATE-TOKEN", "alice-pat")])
        message = json.loads(body)["message"]
        self.assertEqual(status, 504)
        self.assertIn("结果待确认", message)
        self.assertNotIn("删除没有执行", message)
        mr = self.request()
        self.assertEqual(mr["state"], "closed")
        self.assertNotIn(mr["source_branch"], self.state["branches"])
        self.assertIn("会签已凑齐，正在删除", self.state["notes"][0][2])  # the record predates the deletion
        self.assertIn("结果待确认", self.state["notes"][1][2])
        self.assertIn("UNKNOWN project 10 for !1", self.log.getvalue())
        self.state["drop_delete_response"] = self.state["readback_fails"] = False
        self.hook(1, action="update", required=1)  # no automatic retry
        self.assertEqual(self.state["delete_calls"], 1)

    def test_losing_admin_access_mid_request_never_forwards_a_deletion(self):
        # Demoted right after the access check. Had the check come before the lookup, the
        # lookup would then see nothing and the deletion would be forwarded with no votes.
        self.state["demote_after_check"] = True
        status = self.web_delete("/example-group/app")[0]
        self.assertEqual((status, self.state["forwarded"], self.state["deleted"]), (503, [], []))
        # Demoted before the lookup: the target is hidden, and the check that follows refuses.
        status = self.web_delete("/example-group/team/lib")[0]
        self.assertEqual((status, self.state["forwarded"], self.state["deleted"]), (503, [], []))

    def test_admin_access_is_checked_on_every_deletion(self):
        self.assertEqual(self.web_delete("/example-group/app")[0], 303)
        self.state["statistics_denied"] = True  # the same token loses administrator access
        status, _, page = self.web_delete("/example-group/team/lib")
        self.assertEqual(status, 503)
        self.assertIn("no administrator access", page.decode())
        status = self.send("DELETE", "/example-group/hidden-project", header_list=[("PRIVATE-TOKEN", "carol-pat")])[0]
        self.assertEqual((status, self.state["forwarded"]), (503, []))

    def test_hooks_only_act_on_own_requests(self):
        self.web_delete("/example-group/app")
        self.state["approvals"][30, 1] = [1, 2, 3]
        self.hook(1, project_id=99)
        self.request()["author"] = {"id": 2}  # same branch name, but not created by the service
        self.hook(1)
        self.assertEqual(self.state["deleted"], [])
        self.request()["author"] = {"id": 90}
        self.hook(1, action="update")  # any event re-counts
        self.assertEqual(self.state["deleted"], [("project", 10)])

    def test_hooks_are_not_served_on_the_proxied_port(self):
        self.web_delete("/example-group/app")
        self.state["approvals"][30, 1] = [1, 2, 3]
        payload = json.dumps({"object_kind": "merge_request", "project": {"id": 30}, "object_attributes": {"iid": 1}}).encode()
        for path in ("/hook", "/-/countersign/hook"):
            self.send("POST", path, payload, header_list=[("Content-Type", "application/json"), ("X-HTTP-Method-Override", "PATCH")])
        self.hooks[2].queue.join()
        self.assertEqual(self.state["deleted"], [])

    def test_closing_a_request_removes_its_branch(self):
        self.web_delete("/example-group/app")
        mr = self.request()
        mr["state"], mr["closed_by"] = "closed", {"id": 2}
        self.hook(1, action="close")
        self.assertNotIn(mr["source_branch"], self.state["branches"])
        self.assertEqual((self.state["deleted"], mr["labels"], self.state["labels"]), ([], ["已拒绝"], [("已拒绝", "#8f8f8f")]))
        self.hook(1, action="update")
        self.assertEqual(mr["labels"], ["已拒绝"])

    def test_a_request_closed_by_the_service_account_is_not_marked_refused(self):
        self.state["labels_fail"] = True
        self.send("DELETE", "/api/v4/projects/10", required=1, header_list=[("PRIVATE-TOKEN", "alice-pat")])
        self.assertEqual((self.state["deleted"], self.request()["labels"]), ([("project", 10)], []))
        self.state["labels_fail"] = False
        self.hook(1, action="update", required=1)  # closed by the program, with its outcome note: the label is made good
        self.assertEqual(self.request()["labels"], ["已删除"])
        # Closed by the program without an outcome note (the note was lost): no label at all.
        self.state["labels_fail"] = True
        self.web_delete("/groups/example-group/team", who="alice", required=1)
        self.state["labels_fail"] = False
        self.state["notes"] = [note for note in self.state["notes"] if note[:2] != (30, 2)]
        self.hook(2, action="update", required=1)
        self.assertEqual(self.request(2)["labels"], [])

    def test_a_label_that_cannot_be_set_does_not_change_the_outcome(self):
        self.state["labels_fail"] = True
        status = self.send("DELETE", "/api/v4/projects/10", required=1, header_list=[("PRIVATE-TOKEN", "alice-pat")])[0]
        self.assertEqual((status, self.state["deleted"], self.request()["labels"]), (202, [("project", 10)], []))
        self.assertIn("WARN could not label !1 已删除: GET projects/30/labels returned 500", self.log.getvalue())
        self.assertNotIn("ERROR", self.log.getvalue())
        self.state["labels_fail"] = False
        self.state["labels"].append(("已删除", "#000000"))  # created by hand meanwhile: reused as it is
        self.web_delete("/groups/example-group/team", who="alice", required=1)
        self.assertEqual((self.request(2)["labels"], self.state["labels"]), (["已删除"], [("已删除", "#000000")]))

    def test_a_failed_deletion_closes_the_request(self):
        self.state["delete_status"] = 400
        self.web_delete("/example-group/app", who="alice")
        self.state["approvals"][30, 1] = [3]
        self.hook(1)
        self.assertEqual(self.request()["state"], "closed")
        self.assertIn("失败：GitLab 返回 400（boom）。申请已关闭", self.state["notes"][1][2])
        self.hook(1, action="update")  # a used request is not tried again
        self.assertEqual((self.state["delete_calls"], self.state["deleted"]), (1, []))

    def test_assignee_rejection_falls_back_to_the_mention(self):
        self.state["reject_assignee"] = True
        self.assertEqual(self.web_delete("/example-group/app")[0], 303)
        self.assertEqual(self.request()["assignee_ids"], [])

    def test_token_problems_refuse_with_503(self):
        self.write_secret(self.token_file, "")
        status, _, page = self.web_delete("/example-group/app")
        self.assertEqual(status, 503)
        self.assertIn("删除没有执行", page.decode())
        self.write_secret(self.token_file, "stale-token-7")
        self.assertEqual(self.web_delete("/example-group/app")[0], 503)
        self.assertIn("service token was rejected", self.log.getvalue())
        self.assertEqual((self.state["mrs"], self.state["forwarded"]), ({}, []))

    def test_a_renewed_token_for_another_account_is_picked_up(self):
        self.web_delete("/example-group/app")
        self.state["users"][91] = {"id": 91, "username": "countersign-bot-2", "is_admin": True, "state": "active", "bot": False}
        self.state["credentials"]["PRIVATE-TOKEN=svc-token-2"] = (91, ["api"])
        self.write_secret(self.token_file, "svc-token-2")
        self.state["approvals"][30, 1] = [1, 2, 3]
        self.hook(1)  # The request was opened by the old account, so it is no longer trusted.
        self.assertEqual(self.state["deleted"], [])

    def test_headers_are_preserved_and_hop_by_hop_headers_removed(self):
        status, response_headers, _ = self.send("POST", "/example-group/app/-/issues", b"x=1", header_list=[
            ("X-Custom", "one"), ("X-Custom", "two"), ("Cookie", "_gitlab_session=s"),
            ("Connection", "keep-alive, X-Hop"), ("Keep-Alive", "timeout=5"), ("TE", "trailers"),
            ("X-Hop", "drop"), ("Upgrade", "h2c")])
        self.assertEqual(status, 201)
        sent = self.state["forwarded"][0][2]
        names = [name.lower() for name, _ in sent]
        self.assertEqual([value for name, value in sent if name.lower() == "x-custom"], ["one", "two"])
        self.assertIn(("Host", "gitlab.example.com"), sent)
        for hop in ("keep-alive", "te", "x-hop", "upgrade"):
            self.assertNotIn(hop, names)
        self.assertEqual([value for name, value in response_headers if name.lower() == "set-cookie"], ["a=1", "b=2"])

    def test_redirects_are_returned_not_followed(self):
        status, response_headers, _ = self.send("POST", "/redirect", b"a=1")
        self.assertEqual((status, self.location(response_headers)), (302, "/elsewhere"))

    def test_large_bodies_are_streamed_intact(self):
        data = bytes(range(256)) * (12 * 4096)  # 12 MiB, above the inspection limit
        status, _, response = self.send("POST", "/example-group/app/uploads", data,
                                        header_list=[("Content-Type", "application/octet-stream")])
        self.assertEqual((status, response), (201, b"upstream:" + hashlib.sha256(data).hexdigest().encode()))
        data = data[:-64] + b"helper_method_name _method=delete"
        upload = multipart(b"up", (b'Content-Disposition: form-data; name="file"; filename="log.bin"', data))
        status, _, response = self.send("POST", "/example-group/app/uploads", upload,
                                        header_list=[("Content-Type", "multipart/form-data; boundary=up")])
        self.assertEqual((status, response), (201, b"upstream:" + hashlib.sha256(upload).hexdigest().encode()))

    def test_uninspectable_requests_are_refused(self):
        padding = b"x" * (dc.MAX_INSPECTED_BODY + 1)
        for content_type in ("application/x-www-form-urlencoded", "application/x-www-form-urlencoded,x"):
            self.assertEqual(self.send("POST", "/example-group/app", b"_method=delete&" + padding,
                                       header_list=[("Content-Type", content_type)])[0], 413, content_type)
        padded = multipart(b"pad", (b'Content-Disposition: form-data; name="file"; filename="a"', padding),
                           (b"Content-ID: _method", b"delete"))
        self.assertEqual(self.send("POST", "/example-group/app", padded,
                                   header_list=[("Content-Type", "multipart/form-data; boundary=pad")])[0], 413)
        with socket.create_connection(("127.0.0.1", self.servers[2].server_address[1]), 10) as sock:
            sock.sendall(b"POST /example-group/app HTTP/1.1\r\nHost: gitlab.example.com\r\n"
                         b"Transfer-Encoding: chunked\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n"
                         b"e\r\n_method=delete\r\n0\r\n\r\n")
            response = http.client.HTTPResponse(sock)
            response.begin()
            self.assertEqual(response.status, 400)
        self.assertEqual(self.state["forwarded"], [])

    def test_health_and_routing_check(self):
        self.assertEqual(self.send("GET", "/healthz")[::2], (200, b"ok\n"))
        status, _, body = self.send("POST", dc.CHECK_PATH)
        self.assertEqual((status, body), (200, b"countersign: requests reach this service\n"))
        self.assertEqual(self.state["forwarded"], [])

    def test_no_credentials_in_logs(self):
        self.send("DELETE", "/api/v4/projects/10?private_token=bob-pat")
        self.web_delete("/example-group/team/lib")
        self.write_secret(self.token_file, "stale-token-7")
        self.web_delete("/example-group/app")
        for secret in ("bob-pat", "svc-token", "stale-token-7", "_gitlab_session", "csrf-carol", KEY):
            self.assertNotIn(secret, self.log.getvalue())

    # Merging into a controlled branch ----------------------------------------
    def open_mr(self, project=60, iid=1, author=4, sha=SHA_A, created="2026-11-29T01:00:00.000Z", target="main", **extra):
        path = self.state["projects"][project]["path_with_namespace"]
        mr = {"iid": iid, "project_id": project, "state": "opened", "sha": sha, "author": {"id": author}, "title": "Add feature",
              "source_branch": "feature", "target_branch": target, "merge_when_pipeline_succeeds": False, "merge_user": None,
              "merge_commit_sha": None, "web_url": f"http://gitlab.example.com/{path}/-/merge_requests/{iid}",
              "references": {"full": f"{path}!{iid}"}}
        mr.update(extra)
        self.state["mrs"][project, iid] = mr
        self.state["versions"][project, iid] = [{"id": 1, "head_commit_sha": sha, "created_at": created}]
        return mr

    def push(self, mr, sha=SHA_B, created="2026-11-29T03:00:00.000Z"):
        mr["sha"] = sha
        self.state["versions"][mr["project_id"], mr["iid"]].append({"id": 2, "head_commit_sha": sha, "created_at": created})

    def approve(self, user_id, when=FRESH, project=60, iid=1):
        entries = [entry for entry in self.state["approvals"].get((project, iid), []) if entry[0] != user_id]
        self.state["approvals"][project, iid] = entries + [(user_id, when)]

    def merge_hook(self, iid=1, action="approved", project=60, required="merge", **attributes):
        self.hook(iid, action, project, required, **dict({"target_branch": self.state["mrs"][project, iid]["target_branch"]}, **attributes))

    def records(self):
        """The notes other than the status note, which is posted once and then edited in place."""
        return [note for note in self.state["notes"] if not note[2].startswith(dc.STATUS_MARK)]

    def status(self, project=60, iid=1):
        found = [note for note in self.state["notes"] if note[:2] == (project, iid) and note[2].startswith(dc.STATUS_MARK)]
        self.assertLessEqual(len(found), 1)
        return found[0][2][len(dc.STATUS_MARK):] if found else None

    def test_a_status_note_says_who_has_to_sign_and_is_then_edited(self):
        mr = self.open_mr()
        self.merge_hook(action="open")
        self.assertEqual(self.status(), "合入 main 需要会签，请以下名册里的人点 Approve：\n\n"
                                        "| 名册 | 可签字的人 | 需要 | 已签 |\n| --- | --- | --- | --- |\n"
                                        "| first | @both @carol @dev1 @dev2 @dev3 | 1 | 0 |\n| second | @both @qa1 | 1 | 0 |\n\n"
                                        "签齐后由 countersign-bot 自动合并；推新提交后此前的签字作废，要重新签。")
        self.assertEqual((len(self.state["notes"]), self.state["note_edits"], self.records()), (1, [], []))
        self.approve(6, "2026-11-29T10:30:00.000+08:00")
        self.merge_hook()
        self.assertEqual((len(self.state["notes"]), self.state["note_edits"]), (1, [(60, 1, 1)]))  # edited, not posted again
        status = self.status()
        self.assertTrue(status.startswith("合入 main 需要会签（已签 1/2 个名册），请以下名册里的人点 Approve：\n\n"))
        self.assertIn("| first | @both @carol @dev1 @dev2 @dev3 | 1 | ✅ 张三 10:30 |\n| second | @both @qa1 | 1 | 0 |\n\n还差：second\n\n签齐后由", status)
        self.merge_hook()  # nothing changed: no edit
        self.assertEqual(len(self.state["note_edits"]), 1)
        self.approve(8)
        self.merge_hook()
        self.assertEqual((mr["state"], self.status(), len(self.state["notes"])), ("merged", "已由 countersign-bot 合并，会签记录见下方留言和合并提交信息。", 2))
        self.assertTrue(self.records()[0][2].startswith(dc.RECORD_LEAD))  # the formal record is its own note
        self.assertEqual(self.state["note_edits"], [(60, 1, 1), (60, 1, 1), (60, 1, 1)])  # progress 2/2, then merged

    def test_the_status_note_lists_the_maintainers_and_summarizes_large_rosters(self):
        self.open_mr(project=61)
        self.merge_hook(project=61, action="open", required="multi")
        self.assertIn("| first | @both @carol @dev1 @dev2 @dev3 | 1 | 0 |\n| second | @both @qa1 | 1 | 0 |\n| 负责人 | @dev1 @dev2 | 1 | 0 |", self.status(61))
        listed = dc.MAX_LISTED
        dc.MAX_LISTED = 4
        try:
            self.open_mr(iid=2)
            self.merge_hook(iid=2, action="open")
        finally:
            dc.MAX_LISTED = listed
        self.assertIn("| first | 名册内 5 人 | 1 | 0 |\n| second | @both @qa1 | 1 | 0 |", self.status(60, 2))

    def test_the_service_account_and_bots_are_neither_listed_nor_counted_as_maintainers(self):
        self.state["members"][("project", 61, 90)] = 50  # the service account owns the controlled group
        self.state["members"][("project", 61, 95)] = 40  # a group access token's bot user
        mr = self.open_mr(project=61)
        self.approve(4, project=61)  # roster first
        self.approve(8, project=61)  # roster second
        self.approve(90, project=61)
        self.approve(95, project=61)
        self.merge_hook(project=61, required="multi")
        self.assertEqual((mr["state"], self.state["merge_calls"]), ("opened", []))
        self.assertIn("| 负责人 | @dev1 @dev2 | 1 | 0 |", self.status(61))
        for name in ("@countersign-bot", "@group_50_bot"):
            self.assertNotIn(name, self.status(61))  # the footer names the bot as the merger; nobody is asked to sign as it
        self.assertIn(f"COUNT !1 in example-group/controlled/sub/lib at {SHA_A}: first 1/1, second 1/1, 负责人 0/1", self.log.getvalue())
        self.approve(7, project=61)  # a human Maintainer
        self.merge_hook(project=61, required="multi")
        self.assertEqual(mr["state"], "merged")

    def test_a_push_clears_the_status_note_and_keeps_the_mentions(self):
        mr = self.open_mr()
        self.approve(6)
        self.merge_hook()
        self.assertIn("✅ 张三", self.status())
        self.push(mr)
        self.merge_hook(action="update", oldrev=SHA_A)
        self.assertEqual(self.status(), f"推送了新提交（{SHA_B[:8]}），此前的签字作废，请重新 Approve：\n\n"
                                        "| 名册 | 可签字的人 | 需要 | 已签 |\n| --- | --- | --- | --- |\n"
                                        "| first | @both @carol @dev1 @dev2 @dev3 | 1 | 0 |\n| second | @both @qa1 | 1 | 0 |\n\n"
                                        "签齐后由 countersign-bot 自动合并；推新提交后此前的签字作废，要重新签。")
        self.assertIn(f"STALE !1 in example-group/controlled/app: 1 earlier approval(s) do not count for {SHA_B}", self.log.getvalue())
        self.assertEqual((len(self.state["notes"]), len(self.state["note_edits"]), self.records()), (1, 1, []))
        self.merge_hook(action="update", oldrev=SHA_A)  # the same push, delivered again: nothing to edit
        self.assertEqual(len(self.state["note_edits"]), 1)
        quiet = self.open_mr(iid=2)  # a push with no earlier signatures just keeps the note current
        self.merge_hook(iid=2, action="open")
        self.push(quiet)
        self.merge_hook(iid=2, action="update", oldrev=SHA_A)
        self.assertTrue(self.status(60, 2).startswith("合入 main 需要会签，"))
        self.assertNotIn("STALE !2", self.log.getvalue())

    def test_a_deleted_status_note_is_posted_again(self):
        self.open_mr()
        self.merge_hook(action="open")
        self.state["notes"] = []  # someone deleted it
        self.approve(6)
        self.merge_hook()
        self.assertTrue(self.status().startswith("合入 main 需要会签（已签 1/2 个名册）"))
        self.assertEqual((len(self.state["notes"]), self.state["note_edits"]), (1, []))

    def test_a_draft_is_merged_only_once_the_mark_is_removed(self):
        mr = self.open_mr(draft=True)
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"], self.records()), ("opened", [], []))
        self.assertEqual(self.status(), "签字已齐（2/2），MR 仍是草稿；去掉草稿标记后自动合并。")
        self.assertIn(f"DRAFT !1 in example-group/controlled/app at {SHA_A}: signed by 6,8, merges once the draft mark is removed", self.log.getvalue())
        self.assertNotIn("FAILED", self.log.getvalue())
        mr["draft"] = False
        self.merge_hook(action="update")
        self.assertEqual((mr["state"], self.status()), ("merged", "已由 countersign-bot 合并，会签记录见下方留言和合并提交信息。"))

    def test_partly_signed_rosters_show_their_count_without_a_check_mark(self):
        self.open_mr(must_succeed=True, head_pipeline={"status": "failed"})  # GitLab refuses the merge, so the table stays
        self.approve(8, "2026-11-29T10:30:00.000+08:00")
        self.approve(6, "2026-11-29T10:31:00.000+08:00")
        self.merge_hook(required="strict")
        self.assertIn("| first | @both @carol @dev1 @dev2 @dev3 | 1 | ✅ 张三 10:31 |\n| second | @both @qa1 | 2 | 1/2 李四 10:30 |", self.status())
        self.approve(9, "2026-11-29T10:32:00.000+08:00")
        self.merge_hook(required="strict")
        self.assertIn("| 2 | ✅ 李四 10:30、赵六 10:32 |", self.status())

    def test_an_automatic_merge_is_withdrawn_even_when_the_status_note_cannot_be_built(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertTrue(mr["merge_when_pipeline_succeeds"])
        self.state["approvals"][60, 1] = [(6, FRESH)]
        engine = self.servers["merge"].engine
        eligible = engine.eligible

        def broken(roster, project):
            raise dc.GitLabError("members unreadable")

        engine.eligible = broken  # building the status note fails before any note is written
        try:
            self.merge_hook(action="unapproved")
        finally:
            engine.eligible = eligible
        self.assertEqual((mr["merge_when_pipeline_succeeds"], self.state["cancelled"]), (False, [(60, 1)]))

    def test_the_status_note_is_found_behind_a_long_discussion(self):
        self.open_mr()
        self.merge_hook(action="open")
        self.assertEqual(len(self.state["notes"]), 1)
        for number in range(520):
            self.state["notes"].append((60, 1, f"讨论 {number}", 4))
        self.approve(6)
        self.merge_hook()
        statuses = [index for index, note in enumerate(self.state["notes"], 1) if note[2].startswith(dc.STATUS_MARK)]
        self.assertEqual((statuses, self.state["note_edits"]), ([1], [(60, 1, 1)]))

    def test_an_automatic_merge_is_withdrawn_before_the_status_note_is_touched(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertTrue(mr["merge_when_pipeline_succeeds"])
        self.state["approvals"][60, 1] = [(6, FRESH)]
        self.state["fail_notes_from"] = 0  # the status note cannot be written
        calls = len(self.state["api_calls"])
        self.merge_hook(action="unapproved")
        since = self.state["api_calls"][calls:]
        self.assertFalse(mr["merge_when_pipeline_succeeds"])
        self.assertLess(since.index("POST /api/v4/projects/60/merge_requests/1/cancel_auto_merge"),
                        since.index("PUT /api/v4/projects/60/merge_requests/1/notes/1"))

    def test_named_members_who_cannot_sign_are_not_listed_and_renamed_ones_show_their_new_name(self):
        self.state["users"][97]["state"] = "blocked"
        self.state["users"][6]["username"] = "dev1-renamed"
        self.open_mr()
        self.merge_hook(action="open")
        self.assertIn("| first | @both @carol @dev1-renamed @dev2 | 1 | 0 |", self.status())
        self.assertNotIn("dev3", self.status())

    def test_notes_are_searched_to_the_last_page(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()  # the status note and the record are the two oldest notes
        for number in range(520):
            self.state["notes"].append((60, 1, f"讨论 {number}", 4))
        self.merge_hook()  # nothing changed: the old notes are found, nothing is written again
        self.assertEqual(len([note for note in self.state["notes"] if len(note) == 3]), 2)
        self.assertEqual(self.state["cancelled"], [])

    def test_a_requests_project_under_a_controlled_group_still_merges_its_own_requests(self):
        self.state["projects"][30]["namespace"] = {"kind": "group", "full_path": "example-group/controlled"}
        mr = self.open_mr(project=30)  # an ordinary merge request in the requests project, not a deletion request
        self.approve(6, project=30)
        self.approve(8, project=30)
        self.merge_hook(project=30)
        self.assertEqual(mr["state"], "merged")

    def test_an_automatic_merge_is_announced_in_the_status_note(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertEqual((mr["merge_when_pipeline_succeeds"], self.status()), (True, "会签已齐（2/2），流水线成功后由 countersign-bot 合并。"))

    def test_merge_needs_a_fresh_signature_from_every_roster(self):
        mr = self.open_mr()
        self.approve(6)  # roster first only
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"], self.records()), ("opened", [], []))
        self.assertIn(f"COUNT !1 in example-group/controlled/app at {SHA_A}: first 1/1, second 0/1", self.log.getvalue())
        self.approve(8, "2026-11-29T02:05:00.000Z")  # roster second
        self.merge_hook()
        self.assertEqual(mr["state"], "merged")
        project, iid, data, noted_before = self.state["merge_calls"][0]
        self.assertEqual((project, iid, data["sha"], noted_before), (60, 1, SHA_A, 2))  # the status note and the record were on the request first
        self.assertNotIn("auto_merge", data)
        message = data["merge_commit_message"]
        self.assertEqual(message, "Merge branch 'feature' into 'main'\n\nAdd feature\n\n会签记录：\n"
                                  "- first：张三 @dev1，签字时间 2026-11-29 02:00:00 +00:00\n"
                                  "- second：李四 @qa1，签字时间 2026-11-29 02:05:00 +00:00\n\n"
                                  f"签字对应的提交：{SHA_A}\n合并请求：http://gitlab.example.com/example-group/controlled/app/-/merge_requests/1\n\n"
                                  "See merge request example-group/controlled/app!1")
        self.assertEqual(len(self.records()), 1)
        project, iid, body = self.records()[0]
        self.assertEqual((project, iid), (60, 1))
        # Markdown: the table is closed by a blank line, so the lines after it stay their own paragraph.
        self.assertEqual(body, "签字已齐，尝试合并。\n\n| 名册 | 签字人 | 签字时间 |\n| --- | --- | --- |\n"
                               "| first | 张三 @dev1 | 2026-11-29 02:00:00 +00:00 |\n| second | 李四 @qa1 | 2026-11-29 02:05:00 +00:00 |\n\n"
                               f"签字对应的提交：{SHA_A}\n\n合并请求：http://gitlab.example.com/example-group/controlled/app/-/merge_requests/1")
        self.assertIn(f"EXECUTED merge !1 in example-group/controlled/app at {SHA_A} signed by 6,8", self.log.getvalue())
        self.assertNotIn("ERROR", self.log.getvalue())

    def test_approvals_older_than_the_latest_push_do_not_count(self):
        mr = self.open_mr()
        self.approve(6, "2026-11-29T02:00:00.000Z")
        self.approve(8, "2026-11-29T02:30:00.000Z")
        self.push(mr, created="2026-11-29T03:00:00.000Z")  # GitLab CE keeps the approvals; they are now stale
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"]), ("opened", []))
        self.approve(6, "2026-11-29T03:00:00.000Z")  # exactly at the push: not later, so stale
        self.approve(8, "2026-11-29T03:02:00.000Z")
        self.merge_hook()
        self.assertEqual(mr["state"], "opened")
        self.approve(6, "2026-11-29T03:01:00.000Z")
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"][0][2]["sha"]), ("merged", SHA_B))

    def test_the_authors_own_approval_counts(self):
        mr = self.open_mr(author=4)  # carol is named in roster first
        self.approve(4)
        self.approve(8)
        self.merge_hook()
        self.assertEqual(mr["state"], "merged")
        message = self.state["merge_calls"][0][2]["merge_commit_message"]
        self.assertIn("- first：Carol @carol", message)
        self.assertIn("- second：李四 @qa1", message)

    def test_approvals_from_outside_the_rosters_do_not_count(self):
        mr = self.open_mr()
        self.state["users"][97]["state"] = "blocked"  # named in roster first, blocked since the rules were loaded
        self.approve(2)   # alice: an administrator, but named nowhere
        self.approve(3)   # bob
        self.approve(95)  # a group access token's bot user
        self.approve(97)
        self.approve(8)
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"], self.records()), ("opened", [], []))
        self.assertIn(f"COUNT !1 in example-group/controlled/app at {SHA_A}: first 0/1, second 1/1", self.log.getvalue())
        self.approve(7)
        self.merge_hook()
        self.assertEqual(mr["state"], "merged")
        message = self.state["merge_calls"][0][2]["merge_commit_message"]
        for name in ("alice", "bob", "group_50_bot", "dev3"):
            self.assertNotIn(name, message)

    def test_one_person_in_two_rosters_counts_once(self):
        mr = self.open_mr()
        self.approve(9)  # 赵六 is in both rosters: one person, one vote
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"]), ("opened", []))
        self.approve(6)
        self.merge_hook()
        self.assertEqual(mr["state"], "merged")
        message = self.state["merge_calls"][0][2]["merge_commit_message"]
        self.assertIn("- first：张三 @dev1", message)
        self.assertIn("- second：赵六 @both", message)
        self.assertEqual(message.count("@both"), 1)

    def test_a_maintainer_roster_follows_the_projects_members(self):
        mr = self.open_mr(project=61)  # covered by both rules: first, second and the project's Maintainers
        self.approve(4, project=61)  # carol: a Developer of the project, named in roster first
        self.approve(8, project=61)  # qa1: roster second
        self.merge_hook(project=61, required="multi")
        self.assertEqual((mr["state"], self.state["merge_calls"]), ("opened", []))
        self.assertIn(f"COUNT !1 in example-group/controlled/sub/lib at {SHA_A}: first 1/1, second 1/1, 负责人 0/1", self.log.getvalue())
        self.approve(7, project=61)  # dev2: a Maintainer of the project
        self.merge_hook(project=61, required="multi")
        self.assertEqual(mr["state"], "merged")
        message = self.state["merge_calls"][0][2]["merge_commit_message"]
        for text in ("- first：Carol @carol", "- second：李四 @qa1", "- 负责人：王五 @dev2"):
            self.assertIn(text, message)
        self.assertTrue(any(call.endswith("/projects/61/members/all/7") for call in self.state["api_calls"]))

    def test_one_person_has_one_vote_across_the_rules_covering_a_project(self):
        mr = self.open_mr(project=61)
        self.approve(7, project=61)  # dev2: named in roster first and a Maintainer of the project
        self.approve(8, project=61)
        self.merge_hook(project=61, required="multi")
        self.assertEqual(mr["state"], "opened")
        self.approve(6, project=61)  # dev1: named in roster first and an Owner: the seats shuffle and fill
        self.merge_hook(project=61, required="multi")
        self.assertEqual(mr["state"], "merged")
        message = self.state["merge_calls"][0][2]["merge_commit_message"]
        self.assertIn("- first：张三 @dev1", message)
        self.assertIn("- 负责人：王五 @dev2", message)
        self.assertEqual((message.count("@dev2"), message.count("@dev1")), (1, 1))
        # A project under the controlled group but outside the subgroup is covered by the first rule alone.
        other = self.open_mr(project=60)
        self.approve(6, project=60)
        self.approve(8, project=60)
        self.merge_hook(project=60, required="multi")
        self.assertEqual(other["state"], "merged")
        self.assertNotIn("负责人", self.state["merge_calls"][1][2]["merge_commit_message"])

    def test_a_head_that_moved_before_the_merge_is_abandoned(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        self.state["move_head_on_merge"] = True  # a push lands between the last read and the merge call
        self.merge_hook()
        self.assertEqual((mr["state"], len(self.state["merge_calls"])), ("opened", 1))
        self.assertIn("ABANDON merge !1 in example-group/controlled/app: the head moved", self.log.getvalue())
        self.assertEqual(len(self.records()), 2)
        self.assertIn(f"合并未执行：提交 {SHA_A} 已不是最新的头提交（GitLab 返回 409", self.records()[1][2])

    def test_a_head_that_moved_while_counting_is_not_merged(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        self.state["move_head_on_mr_get"] = 2  # changed between the count and the re-read
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"], self.records()), ("opened", [], []))
        self.assertIn("SKIP merge !1 in example-group/controlled/app: the head moved while it was being counted", self.log.getvalue())

    def test_a_running_pipeline_turns_into_an_automatic_merge(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertEqual((mr["state"], mr["merge_when_pipeline_succeeds"], mr["merge_user"]["id"]), ("opened", True, 90))
        self.assertEqual([(call[2]["sha"], call[2].get("auto_merge")) for call in self.state["merge_calls"]], [(SHA_A, None), (SHA_A, True)])
        self.assertIn(f"AUTOMERGE !1 in example-group/controlled/app at {SHA_A} signed by 6,8", self.log.getvalue())
        self.assertEqual(len(self.records()), 1)
        self.merge_hook()  # the same event again while it is set up: nothing more is sent
        self.assertEqual((len(self.state["merge_calls"]), len(self.records())), (2, 1))
        self.approve(7)  # one more signer while the pipeline runs: the record and the automatic merge are set up anew
        self.merge_hook()
        self.assertEqual((self.state["cancelled"], len(self.state["merge_calls"]), len(self.records())), ([(60, 1)], 4, 2))
        self.assertTrue(mr["merge_when_pipeline_succeeds"])
        self.assertIn("王五 @dev2", self.records()[1][2])
        self.assertIn("王五 @dev2", self.state["merge_calls"][3][2]["merge_commit_message"])
        self.assertIn("CANCEL merge !1 in example-group/controlled/app: the record differs from the latest one registered, automatic merge withdrawn", self.log.getvalue())
        self.assertIn(f"AUTOMERGE !1 in example-group/controlled/app at {SHA_A} signed by 6,7,8", self.log.getvalue())

    def test_signers_replaced_during_the_pipeline_are_recorded_anew(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertTrue(mr["merge_when_pipeline_succeeds"])
        self.approve(7, "2026-11-29T02:20:00.000Z")  # 王五 signs for roster first as well
        self.merge_hook()
        self.state["approvals"][60, 1] = [(8, FRESH), (7, "2026-11-29T02:20:00.000Z")]  # then 张三 withdraws: still enough
        self.merge_hook(action="unapproved")
        self.assertEqual((mr["merge_when_pipeline_succeeds"], self.state["cancelled"]), (True, [(60, 1), (60, 1)]))
        self.assertEqual((len(self.state["merge_calls"]), len(self.records())), (6, 3))
        message = self.state["merge_calls"][-1][2]["merge_commit_message"]
        self.assertIn("王五 @dev2", message)
        self.assertIn("李四 @qa1", message)
        self.assertNotIn("张三", message)  # the merge commit names the people who signed, not the one who withdrew
        self.assertNotIn("张三", self.records()[2][2])
        self.merge_hook()  # nothing changed since: nothing more is sent
        self.assertEqual((len(self.state["merge_calls"]), len(self.records())), (6, 3))

    def test_signers_back_to_an_earlier_combination_are_registered_again(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()  # 张三 and 李四: the automatic merge is set up
        self.approve(7, "2026-11-29T02:20:00.000Z")
        self.merge_hook()  # 王五 joins: set up again, naming all three
        self.assertIn("王五 @dev2", self.state["merge_calls"][-1][2]["merge_commit_message"])
        self.state["approvals"][60, 1] = [(6, FRESH), (8, FRESH)]
        self.merge_hook(action="unapproved")  # 王五 withdraws: the first two again, but GitLab holds the message naming three
        self.assertEqual((len(self.state["cancelled"]), len(self.state["merge_calls"]), len(self.records())), (2, 6, 3))
        self.assertTrue(mr["merge_when_pipeline_succeeds"])
        self.assertNotIn("王五", self.state["merge_calls"][-1][2]["merge_commit_message"])
        self.assertEqual(self.records()[2][2], self.records()[0][2])  # the same record as at first, written again
        self.merge_hook()  # nothing changed since: nothing more is sent
        self.assertEqual((len(self.state["merge_calls"]), len(self.records())), (6, 3))

    def test_a_users_note_is_never_taken_for_the_record(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertEqual(len(self.records()), 1)
        self.state["notes"].append((60, 1, dc.RECORD_LEAD + dc.TABLE_HEAD + "\n| 伪造 | x @x | 1 |", 4))  # a user pastes a record-looking note
        self.merge_hook()
        self.assertEqual((self.state["cancelled"], len(self.state["merge_calls"]), len(self.records())), ([], 2, 2))

    def test_a_request_retargeted_while_counting_is_not_merged(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        self.state["retarget_on_mr_get"] = 2  # the target branch changed between the count and the re-read; the head did not
        self.merge_hook()
        self.assertEqual((mr["state"], mr["target_branch"], self.state["merge_calls"], self.records()), ("opened", "release", [], []))
        self.assertIn("SKIP merge !1 in example-group/controlled/app: the target branch changed while it was being counted", self.log.getvalue())

    def test_a_head_ahead_of_its_diff_version_waits_for_the_next_event(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        mr["sha"] = SHA_B  # the push landed, GitLab has not written the new diff version yet
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"], self.records()), ("opened", [], []))
        self.assertIn("WARN !1 in example-group/controlled/app: !1: the latest diff version and the merge request head disagree (a push in progress); the next event recounts", self.log.getvalue())
        self.assertNotIn("ERROR", self.log.getvalue())

    def test_withdrawn_approval_cancels_the_automatic_merge(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertTrue(mr["merge_when_pipeline_succeeds"])
        self.state["approvals"][60, 1] = [(6, FRESH)]  # 李四 took the approval back
        self.merge_hook(action="unapproved")
        self.assertEqual((mr["merge_when_pipeline_succeeds"], self.state["cancelled"]), (False, [(60, 1)]))
        self.assertIn("CANCEL merge !1 in example-group/controlled/app: approvals no longer suffice", self.log.getvalue())
        self.approve(8, "2026-11-29T02:10:00.000Z")
        self.merge_hook()
        self.assertEqual((mr["merge_when_pipeline_succeeds"], len(self.state["merge_calls"])), (True, 4))

    def test_a_refused_cancellation_that_leaves_the_merge_armed_is_an_error(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "running"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertTrue(mr["merge_when_pipeline_succeeds"])
        self.state["approvals"][60, 1] = [(6, FRESH)]
        self.state["cancel_refused"] = True
        self.merge_hook(action="unapproved")
        self.assertTrue(mr["merge_when_pipeline_succeeds"])
        self.assertIn("ERROR handling a system hook: cancelling the automatic merge of !1 in example-group/controlled/app returned 409 and it is still set", self.log.getvalue())
        self.assertNotIn("CANCEL", self.log.getvalue())
        self.state["cancel_refused"] = False
        mr["merge_when_pipeline_succeeds"] = False  # someone cancelled it meanwhile: 409 with nothing left to cancel is fine
        self.merge_hook(action="unapproved")
        self.assertEqual(self.log.getvalue().count("ERROR"), 1)

    def test_a_failed_pipeline_is_left_to_gitlab(self):
        mr = self.open_mr(must_succeed=True, head_pipeline={"status": "failed"})
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertEqual((mr["state"], mr["merge_when_pipeline_succeeds"], len(self.state["merge_calls"])), ("opened", False, 2))
        self.assertIn(f"FAILED merge !1 in example-group/controlled/app at {SHA_A}: 405", self.log.getvalue())
        self.assertIn(f"合并未执行（提交 {SHA_A}）：GitLab 返回 405", self.records()[1][2])
        self.merge_hook()  # the same head and signers again: no second record, no second failure note
        self.assertEqual((len(self.records()), len(self.state["merge_calls"])), (2, 4))
        self.approve(7)  # another signer: a fresh record, the failure note is still the same
        self.merge_hook()
        self.assertEqual(len(self.records()), 3)
        self.assertTrue(self.records()[2][2].startswith("签字已齐，尝试合并。\n\n| 名册 | 签字人 | 签字时间 |"))
        self.assertIn("王五 @dev2", self.records()[2][2])
        self.push(mr)  # a new head, signed again and refused again: reported for this head too
        self.approve(6, "2026-11-29T03:05:00.000Z")
        self.approve(8, "2026-11-29T03:06:00.000Z")
        self.merge_hook()
        self.assertEqual(len(self.records()), 5)
        self.assertIn(SHA_B, self.records()[3][2])
        self.assertIn(f"合并未执行（提交 {SHA_B}）：GitLab 返回 405", self.records()[4][2])

    def test_a_push_voids_earlier_signatures(self):
        mr = self.open_mr()
        self.approve(6)
        self.push(mr)
        self.merge_hook(action="update", oldrev=SHA_A)
        self.assertEqual(self.records(), [])  # no note besides the status note
        self.approve(8, "2026-11-29T03:05:00.000Z")
        self.merge_hook()
        self.assertEqual(mr["state"], "opened")  # 张三 signed the old head
        self.approve(6, "2026-11-29T03:06:00.000Z")
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"][0][2]["sha"]), ("merged", SHA_B))

    def test_merge_scope_follows_the_controlled_group_path(self):
        deep = self.open_mr(project=61)  # a subgroup of the controlled group
        self.approve(6, project=61)
        self.approve(8, project=61)
        self.merge_hook(project=61)
        self.assertEqual(deep["state"], "merged")
        lookalike = self.open_mr(project=62)  # example-group/controlled-tools only starts with the same letters
        self.approve(6, project=62)
        self.approve(8, project=62)
        self.merge_hook(project=62)
        other_branch = self.open_mr(project=60, iid=3, target="develop")
        self.approve(6, iid=3)
        self.approve(8, iid=3)
        self.merge_hook(iid=3)
        outside = self.open_mr(project=10)
        self.approve(6, project=10)
        self.approve(8, project=10)
        self.merge_hook(project=10)
        moved = self.open_mr(project=60, iid=4)  # the project was moved out of the controlled group a moment ago
        self.state["projects"][60]["namespace"] = {"kind": "group", "full_path": "example-group/elsewhere"}
        self.approve(6, iid=4)
        self.approve(8, iid=4)
        self.merge_hook(iid=4)
        self.assertEqual([mr["state"] for mr in (lookalike, other_branch, outside, moved)], ["opened"] * 4)
        self.assertEqual(len(self.state["merge_calls"]), 1)
        self.assertEqual([note[:2] for note in self.records()], [(61, 1)])
        self.assertFalse(any("/projects/60/merge_requests/3" in call for call in self.state["api_calls"]))  # not even queued
        self.assertFalse(any("/projects/60/merge_requests/4" in call for call in self.state["api_calls"]))  # the project is read, not the request
        self.assertFalse(any(call.startswith("GET /api/v4/groups/") for call in self.state["api_calls"]))  # the path decides, no group is read
        self.assertNotIn("ERROR", self.log.getvalue())

    def test_merge_needs_an_administrator_token(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        self.state["statistics_denied"] = True
        self.merge_hook()
        self.assertIn("no administrator access", self.log.getvalue())
        self.assertEqual((mr["state"], self.state["merge_calls"], self.records()), ("opened", [], []))
        self.state["statistics_denied"] = False
        self.merge_hook()
        self.assertEqual(mr["state"], "merged")

    def test_nothing_merges_when_the_record_cannot_be_written(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        self.state["fail_notes_from"] = 0
        self.merge_hook()
        self.assertEqual((mr["state"], self.state["merge_calls"], self.records()), ("opened", [], []))
        self.assertIn("NOT EXECUTED merge !1 in example-group/controlled/app: the record could not be written", self.log.getvalue())

    def test_a_lost_merge_answer_is_confirmed_by_reading_back(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        self.state["drop_merge_response"] = True
        self.merge_hook()
        self.assertEqual((mr["state"], len(self.records())), ("merged", 1))
        self.assertIn(f"EXECUTED merge !1 in example-group/controlled/app at {SHA_A} (answer lost, confirmed by reading back", self.log.getvalue())
        self.merge_hook(action="merge")  # our own merge is not flagged afterwards
        self.assertNotIn("ERROR", self.log.getvalue())

    def test_a_lost_merge_answer_without_a_readback_is_reported_as_unknown(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        self.state["drop_merge_response"] = self.state["fail_readback"] = True
        self.merge_hook()
        self.assertEqual((mr["state"], len(self.records())), ("merged", 2))
        self.assertIn(f"UNKNOWN merge !1 in example-group/controlled/app at {SHA_A}", self.log.getvalue())
        self.assertIn(f"合并 {SHA_A} 的结果待确认", self.records()[1][2])
        self.assertNotIn("ERROR", self.log.getvalue())

    def test_names_in_records_cannot_carry_quick_actions(self):
        # Notes are written by an administrator account; a name with a newline could
        # otherwise put /close or /label at the start of a line.
        self.state["users"][6]["name"] = "张三\n/close"
        self.state["users"][8]["name"] = "李|四"  # a pipe would end a table cell
        mr = self.open_mr(title="Add feature\n/merge")
        self.approve(6)
        self.approve(8, "2026-11-29T10:05:00.000+08:00")
        self.merge_hook()
        self.assertEqual(mr["state"], "merged")
        message = self.state["merge_calls"][0][2]["merge_commit_message"]
        body = self.records()[0][2]
        for text in (message, body):
            self.assertIsNone(re.search(r"^/", text, re.M), text)
        self.assertIn("- first：张三 /close @dev1", message)
        self.assertIn("- second：李|四 @qa1，签字时间 2026-11-29 10:05:00 +08:00", message)  # the offset GitLab gave, not converted
        self.assertIn("| first | 张三 /close @dev1 | 2026-11-29 02:00:00 +00:00 |", body)
        self.assertIn("| second | 李\\|四 @qa1 | 2026-11-29 10:05:00 +08:00 |", body)
        self.assertIn("Add feature /merge", message)

    def test_without_a_merge_rule_controlled_projects_are_ignored(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        for required in (1, 2):
            self.merge_hook(required=required)
        self.assertEqual((mr["state"], self.state["merge_calls"], self.records()), ("opened", [], []))
        self.assertFalse(any("/projects/60" in call for call in self.state["api_calls"]))
        self.assertEqual(self.log.getvalue(), "")
        self.merge_hook(required="mergeonly")
        self.assertEqual(mr["state"], "merged")

    def test_merge_logs_carry_no_credentials(self):
        mr = self.open_mr()
        self.approve(6)
        self.approve(8)
        self.merge_hook()
        self.assertEqual(mr["state"], "merged")
        for secret in ("svc-token", KEY):
            self.assertNotIn(secret, self.log.getvalue())

class Hooks(unittest.TestCase):
    def test_queue_is_bounded_and_deduplicated(self):
        release = threading.Event()
        seen = []

        class SlowEngine:
            def handle_hook(self, project_id, iid, kind):
                seen.append((project_id, iid, kind))
                release.wait(5)

        hooks = dc.HookQueue(SlowEngine())
        self.assertTrue(hooks.enqueue((30, 1, "count")))
        while not seen:
            release.wait(0.01)
        self.assertTrue(hooks.enqueue((30, 2, "count")))
        self.assertTrue(hooks.enqueue((30, 2, "count")))  # already waiting: not queued twice
        self.assertTrue(hooks.enqueue((30, 2, "pushed")))  # a different kind of event is
        self.assertEqual(hooks.queue.qsize(), 2)
        for iid in range(3, dc.MAX_QUEUED_HOOKS + 1):
            self.assertTrue(hooks.enqueue((60, iid, "count")))
        self.assertFalse(hooks.enqueue((60, 10_000, "count")))
        release.set()
        hooks.join()
        self.assertEqual(seen[:3], [(30, 1, "count"), (30, 2, "count"), (30, 2, "pushed")])


class PassResult(unittest.TextTestResult):
    def addSuccess(self, test):
        super().addSuccess(test)
        print(f"PASS: countersign / {type(test).__name__} / {test._testMethodName[5:].replace('_', ' ')}", flush=True)


suite = unittest.TestSuite(unittest.defaultTestLoader.loadTestsFromTestCase(case)
                           for case in (Candidates, DeleteDetection, LargeUploadScan, NginxRouting, RulesSyntax, Configuration, Seating, Service, Hooks))
result = unittest.TextTestRunner(stream=sys.stderr, verbosity=0, resultclass=PassResult).run(suite)
if not result.wasSuccessful():
    sys.exit(1)
print(f"All {result.testsRun} countersign tests passed.")
PY
