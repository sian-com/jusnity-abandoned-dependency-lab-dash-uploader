#!/usr/bin/env bash
# 基本仕様チェック（127.0.0.1 の演習環境専用）。外部からの HTTP だけで、次の2点を確かめる。
#   ① 正常系：保存・分割の組み立て・一覧・読み出し・権限の区別が壊れていないこと
#   ② 代表的な不備：3つの入力で保存先の外（無害な目印のフォルダー）へ書き込めないこと、
#      旧受け口から認証なしで保存できないこと
# 修正前の構成では ② が成り立たないため、このスクリプトは失敗（非0終了）する。
set -euo pipefail

cd "$(dirname "$0")/.."
export BASE_URL="http://127.0.0.1:${LAB_PORT:-60280}"

if python3 - <<'PY'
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

problems = []


def check(ok, msg):
    print(f"  {'PASS' if ok else 'FAIL'}: {msg}")
    if not ok:
        problems.append(msg)


print("=== [1] Normal behavior ===")
batch = f"点検-{RUN}"
s = Sent(batch, "第3回 点検記録.txt")
check(s.status == 201 and s.text in (content(s.id) or "") and listed(batch).get(s.id) == "第3回 点検記録.txt", "a text file is saved, listed and read back")
key = secrets.token_hex(8)
one, two = Sent(batch, "parts.txt", key, 1, 2), Sent(batch, "parts.txt", key, 2, 2)
check(one.status == 202 and two.status == 201 and (content(two.id) or "").startswith(one.text) and two.text in (content(two.id) or ""),
      "a file sent in two parts is joined in order")
codes = [Sent(batch, "x.txt", token=None).status, Sent(batch, "x.txt", header="Bearer ").status,
         Sent(batch, "x.txt", token="wrong-" + RUN).status, Sent(batch, "x.txt", token=VIEWER).status]
check(codes == [401, 401, 401, 403], f"uploads without permission are refused (HTTP {codes})")

print("=== [2] Representative gaps must be closed ===")
for label, args in (
    ("batch", {"batch": "../marker", "name": f"a-{RUN}.txt"}),
    ("file_name", {"batch": batch, "name": f"../../marker/b-{RUN}.txt"}),
    ("chunk_key", {"batch": batch, "name": "memo-2.txt", "key": f"../../marker/c-{RUN}", "parts": 2}),
):
    before = marker()
    s = Sent(**args)
    check(marker() == before and s.status < 500, f"{label}: nothing is written to the marker folder outside the store (HTTP {s.status})")
for path in ("/component/chunk-upload", "/component/v1/chunks"):
    s = Sent(batch, f"old-{RUN}.txt", token=None, path=path)
    check(s.refused, f"POST {path} without a token is refused (HTTP {s.status})")

if problems:
    print(f"RESULT: {len(problems)} check(s) failed")
    sys.exit(1)
print("RESULT: all basic checks passed")
PY
then
  echo "BASIC CHECKS PASSED (normal behavior kept, representative gaps closed)"
  echo "4つの観点の多層検証・多層修正の差分・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
else
  rc=$?
  echo "BASIC CHECKS FAILED (exit ${rc}). See the FAIL / ERROR lines above." >&2
  exit 1
fi
