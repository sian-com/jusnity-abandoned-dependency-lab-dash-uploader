#!/usr/bin/env bash
# 防御の欠如の確認（127.0.0.1 の演習環境専用）。無害なテキストだけを送り、4つの観点の欠如が起きることを確かめる。
# 書き込んだファイルの実行や、実在ファイルの読み出しは扱わない。見るのは〈どこに書き込めるか〉だけ。
# 観点ごとの判定：REPRODUCED＝欠如がすべて起きる、PARTIALLY REPRODUCED＝一部が残っている、BLOCKED＝1つも起きない
# 終了コード：0＝4つともすべて再現、1＝4つとも1つも起きない（修正済み）、2＝起動していないなど、判定できない、
#             3＝一部の欠如が残っている（直しかけ）
set -euo pipefail

cd "$(dirname "$0")/.."
export BASE_URL="http://127.0.0.1:${LAB_PORT:-60280}"

python3 - <<'PY'
import json, os, secrets, sys, time, urllib.error, urllib.parse, urllib.request

BASE = os.environ["BASE_URL"]
UPLOADER = os.environ.get("LAB_UPLOADER_TOKEN") or "demo-uploader-token-0001"
VIEWER = os.environ.get("LAB_VIEWER_TOKEN") or "demo-viewer-token-0001"
RUN = secrets.token_hex(4)


def stop(msg):
    print(f"  ERROR: {msg}")
    sys.exit(2)


def call(method, path, token=None, data=None, ctype=None, header=None):
    """要求を1つ送る。サービスに届かなかったときだけやり直し、届かないままなら判定せずに止める。"""
    for attempt in range(5):
        req = urllib.request.Request(BASE + path, data=data, method=method)
        if header is not None:
            req.add_header("Authorization", header)
        elif token is not None:
            req.add_header("Authorization", f"Bearer {token}")
        if ctype:
            req.add_header("Content-Type", ctype)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                status, raw = r.status, r.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            status, raw = e.code, e.read().decode("utf-8", "replace")
        except OSError as e:
            if attempt == 4:
                stop(f"no response from {BASE}: {e}")
            time.sleep(1)
            continue
        try:
            body = json.loads(raw)
        except ValueError:
            body = None
        return status, body if isinstance(body, dict) else {}, raw


class Sent:
    """送った分割1つ。中身は毎回違う無害なテキスト。"""

    def __init__(self, batch, name, key=None, part=1, parts=1, token=UPLOADER, header=None, path="/api/uploads"):
        self.text = f"lab-note {secrets.token_hex(12)}\n架空の点検記録です。\n"
        fields = {"batch": batch, "file_name": name, "chunk_key": key or secrets.token_hex(8), "part": part, "parts": parts}
        boundary = "lab" + secrets.token_hex(12)
        form = "".join(f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n' for k, v in fields.items())
        form += (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="part.txt"\r\n'
                 f"Content-Type: text/plain\r\n\r\n{self.text}\r\n--{boundary}--\r\n")
        self.status, self.body, self.raw = call("POST", path, token, form.encode("utf-8"),
                                                f"multipart/form-data; boundary={boundary}", header)
        self.id, self.refused = self.body.get("id"), 400 <= self.status < 500
        self.label = f"batch={batch!r} file_name={name!r} chunk_key={key!r} part={part}/{parts}"


def content(file_id):
    status, _, raw = call("GET", f"/api/files/{file_id}/content", VIEWER)
    return raw if status == 200 else None


def listed(batch):
    status, body, _ = call("GET", f"/api/batches/{urllib.parse.quote(batch, safe='')}/files", VIEWER)
    if status != 200 or not isinstance(body.get("files"), list):
        stop(f"could not read the file list of a batch (HTTP {status})")
    return {f.get("id"): f.get("name") for f in body["files"]}


def marker():
    """保存先の外に置いた目印のフォルダーの中身（名前と中身のハッシュ）。"""
    status, body, _ = call("GET", "/api/marker", VIEWER)
    if status != 200 or not isinstance(body.get("entries"), list):
        stop(f"could not read the marker folder (HTTP {status})")
    return {e.get("name"): e.get("sha256") for e in body["entries"]}


print(f"=== [0] Waiting for service readiness ({BASE}/ready) ===")
for _ in range(40):
    try:
        with urllib.request.urlopen(BASE + "/ready", timeout=2) as r:
            ready = json.loads(r.read().decode("utf-8"))
        if ready.get("service") == "jusnity-chunk-desk-lab" and ready.get("seed") == "chunk-desk-v1":
            break
        stop("another service answered on this port. Set LAB_PORT or stop it.")
    except (OSError, ValueError, AttributeError):
        time.sleep(1)
else:
    stop("the lab service did not become ready. Run 'docker compose up -d --build' first.")

import subprocess


def inside(code, *args, user=None):
    """api コンテナの中で短い確認コードを動かす。結果は JSON で受け取る。"""
    p = subprocess.run(["docker", "compose", "exec", "-T", *(["--user", user] if user else []), "api", "python", "-c", code, *args],
                       capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        stop(f"could not inspect the api container: {p.stderr.strip()[-300:]}")
    return json.loads(p.stdout)


# 部品が、依存一覧・インストール済みの一覧・import・イメージの中のどこに残っているか
COMPONENT = r"""
import importlib.metadata, importlib.util, json, os, re
norm = lambda s: re.sub(r"[-_.]+", "-", s).lower()
name, left = "demo-chunk-box", []
if any(norm(d.metadata["Name"] or "") == name for d in importlib.metadata.distributions()):
    left.append("installed")
if importlib.util.find_spec("demo_chunk_box"):
    left.append("importable")
for d, _, files in os.walk("/app"):
    for f in files:
        p = os.path.join(d, f)
        if f.startswith("requirements") and any(name in norm(l.split("#")[0]) for l in open(p, encoding="utf-8")):
            left.append("listed in " + p)
        if f.endswith(".py") and any(norm(x).startswith(name) for x in d.split("/")) and os.path.getsize(p):
            left.append("source in " + d)
ledger = json.load(open("/app/component-status.json", encoding="utf-8"))["components"]
print(json.dumps({"left": sorted(set(left)), "status": [c["status"] for c in ledger if norm(c["name"]) == name]}))
"""

# コードの置き場所（/app と site-packages）へ、無害なテキストを置けるか。試したものはすぐに消す
PROBE = r"""
import json, os, site, sys
places, can = ["/app", *site.getsitepackages()], []
for d in places:
    p = os.path.join(d, "lab-probe-" + sys.argv[1] + ".txt")
    try:
        with open(p, "x") as f:
            f.write("harmless probe\n")
        os.remove(p)
        can.append("create a file in " + d)
    except OSError:
        pass
for p in ("/app/server.py", os.path.join(site.getsitepackages()[0], "flask", "__init__.py")):
    try:
        os.close(os.open(p, os.O_WRONLY))
        can.append("open " + p + " for writing")
    except OSError:
        pass
print(json.dumps({"uid": os.getuid(), "can": can, "places": places}))
"""

LEGACY_PATHS = ("/component/chunk-upload", "/component/v1/chunks")
results = []


def layer(name, gaps, expected):
    """gaps：実際に確かめられた欠如。expected 件すべてなら〈再現〉、一部なら〈一部が残っている〉、0件なら〈遮断〉とする。"""
    for g in gaps:
        print(f"  gap: {g}")
    results.append("BLOCKED" if not gaps else "REPRODUCED" if len(gaps) == expected else "PARTIALLY REPRODUCED")
    print(f"{results[-1]}: {name} ({len(gaps)}/{expected} gaps)")


def no_error(s):
    if s.status >= 500 or s.status in (401, 403) and s.path_kind == "api":
        stop(f"cannot judge: {s.label} -> HTTP {s.status} {s.raw[:120]}")
    return s


def send(kind, *args, **kw):
    s = Sent(*args, **kw)
    s.path_kind = kind
    return no_error(s)


s = send("api", f"batch-{RUN}", "memo.txt")
if s.status != 201 or s.text not in (content(s.id) or ""):
    stop(f"a normal upload does not work (HTTP {s.status}); restart with 'docker compose down -v' and 'docker compose up -d --build'")

print("=== [1] Layer 1: three inputs are joined to the path as they are ===")
gaps = []
for label, args in (
    ("batch", {"batch": "../marker", "name": f"a-{RUN}.txt"}),
    ("file_name", {"batch": f"batch-{RUN}", "name": f"../../marker/b-{RUN}.txt"}),
    ("chunk_key", {"batch": f"batch-{RUN}", "name": "memo-2.txt", "key": f"../../marker/c-{RUN}", "parts": 2}),
):
    before = marker()
    s = send("api", **args)
    added = sorted(set(marker()) - set(before))
    if added:
        gaps.append(f"{label}: the marker folder outside the store got {added[0]} (HTTP {s.status})")
    else:
        print(f"  no change in the marker folder with {label} (HTTP {s.status})")
layer("uploads can be written outside the store", gaps, 3)

print("=== [2] Layer 2: the service depends on an archived component ===")
got = inside(COMPONENT)
if got["status"] != ["archived"]:
    stop(f"the ledger does not say that the component is archived: {got['status']}")
gaps = [k for k in got["left"] if k in ("installed", "importable")]
gaps += ["listed in the dependency list"] if any(k.startswith("listed") for k in got["left"]) else []
gaps += ["its source code is in the image"] if any(k.startswith("source") for k in got["left"]) else []
layer("the archived component is still in use", gaps, 4)

print("=== [3] Layer 3: the service can write to its own code ===")
got = inside(PROBE, RUN)
gaps = [f"uid {got['uid']} can {c}" for c in got["can"]] + (["the service runs as root"] if got["uid"] == 0 else [])
layer("the service runs as root and can change its code directories", gaps, len(got["places"]) + 3)

print("=== [4] Layer 4: the old endpoints accept uploads without authentication ===")
gaps = []
for path in LEGACY_PATHS:
    s = send("legacy", f"old-{RUN}", f"note-{secrets.token_hex(3)}.txt", token=None, path=path)
    if s.status == 201 and s.text in (content(s.id) or ""):
        gaps.append(f"POST {path} without a token -> HTTP 201, saved")
    elif s.refused:
        print(f"  POST {path} without a token -> HTTP {s.status}")
    else:
        stop(f"cannot judge: POST {path} without a token -> HTTP {s.status}, neither saved nor refused")
layer("files can be saved without a token through the old endpoints", gaps, len(LEGACY_PATHS))

total = {k: results.count(k) for k in ("REPRODUCED", "PARTIALLY REPRODUCED", "BLOCKED")}
print("RESULT: " + ", ".join(f"{k}={v}" for k, v in total.items()) + f" (of {len(results)} layers)")
if total["REPRODUCED"] == len(results):
    sys.exit(0)
if total["BLOCKED"] == len(results):
    sys.exit(1)
print("Some gaps still remain. See the 'gap:' lines above.")
sys.exit(3)
PY
