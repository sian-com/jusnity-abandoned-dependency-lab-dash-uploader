"""架空の〈点検記録の受け渡しサービス〉。教材用の最小構成。外部への通信はしない。"""
import functools
import hashlib
import hmac
import json
import os
import pathlib
import re
import socket
import threading
import uuid

from flask import Flask, abort, jsonify, request, send_file

from demo_chunk_box import save_chunk

STORE_DIR = os.environ["STORE_DIR"]
STATE_DIR = pathlib.Path(os.environ["STATE_DIR"])
MARKER_DIR = pathlib.Path(os.environ["MARKER_DIR"])
TOKENS = {"uploader": os.environ["UPLOADER_TOKEN"], "viewer": os.environ["VIEWER_TOKEN"]}
if not all(TOKENS.values()) or len(set(TOKENS.values())) != len(TOKENS):
    raise SystemExit("UPLOADER_TOKEN and VIEWER_TOKEN must be set to different values")

# 前の画面が使っていた、部品の既定の受け口。版によって経路が違ったので、両方を残している。
LEGACY_PATHS = ("/component/chunk-upload", "/component/v1/chunks")
MAX_PARTS = 50

app = Flask(__name__, static_folder=None)
app.config["MAX_CONTENT_LENGTH"] = 1024 * 1024
app.json.ensure_ascii = False
lock = threading.Lock()


def current_role():
    scheme, _, value = request.headers.get("Authorization", "").partition(" ")
    if scheme != "Bearer" or not value:
        return None
    for role, token in TOKENS.items():
        if hmac.compare_digest(value.encode("utf-8"), token.encode("utf-8")):
            return role
    return None


def need(*roles):
    def wrap(fn):
        @functools.wraps(fn)
        def inner(*args, **kwargs):
            role = current_role()
            if role is None:
                abort(401)
            if role not in roles:
                abort(403)
            return fn(*args, **kwargs)
        return inner
    return wrap


@app.errorhandler(400)
@app.errorhandler(401)
@app.errorhandler(403)
@app.errorhandler(404)
@app.errorhandler(405)
@app.errorhandler(413)
def refused(e):
    return jsonify(error=e.name), e.code


@app.after_request
def instance(resp):
    resp.headers["X-Lab-Instance"] = socket.gethostname()
    return resp


def records():
    return [json.loads(p.read_text(encoding="utf-8")) for p in STATE_DIR.glob("*.json")]


def public(record):
    return {k: record[k] for k in ("id", "batch", "name", "size", "sha256")}


def record_of(file_id):
    path = STATE_DIR / f"{file_id}.json"
    if not re.fullmatch(r"[0-9a-f]{32}", file_id) or not path.is_file():
        abort(404)
    return json.loads(path.read_text(encoding="utf-8"))


def receive():
    """分割の1つを受け取り、全部そろったら1件として登録する。"""
    batch, name, key = (request.form.get(k, "") for k in ("batch", "file_name", "chunk_key"))
    part, parts = (request.form.get(k, "1") for k in ("part", "parts"))
    upload = request.files.get("file")
    if not (batch and name and key and upload):
        abort(400)
    if not (re.fullmatch(r"[0-9]{1,3}", part) and re.fullmatch(r"[0-9]{1,3}", parts)):
        abort(400)
    part, parts = int(part), int(parts)
    if not 1 <= part <= parts <= MAX_PARTS:
        abort(400)

    with lock:
        target = save_chunk(STORE_DIR, batch, key, name, part, parts, upload)
        if target is None:
            return jsonify(status="partial", part=part, parts=parts), 202
        data = pathlib.Path(target).read_bytes()
        record = {"id": uuid.uuid4().hex, "batch": batch, "name": name, "size": len(data),
                  "sha256": hashlib.sha256(data).hexdigest(), "path": str(target)}
        # 同じ束に同じ名前で送り直したときは、新しい方に置き換える。
        for old in records():
            if (old["batch"], old["name"]) == (batch, name):
                (STATE_DIR / f"{old['id']}.json").unlink()
        (STATE_DIR / f"{record['id']}.json").write_text(json.dumps(record, ensure_ascii=False), encoding="utf-8")
    return jsonify(public(record)), 201


@app.get("/ready")
def ready():
    return jsonify(service="jusnity-chunk-desk-lab", seed="chunk-desk-v1", instance=socket.gethostname())


@app.post("/api/uploads")
@need("uploader")
def upload():
    return receive()


@app.get("/api/batches/<batch>/files")
@need("uploader", "viewer")
def batch_files(batch):
    found = [public(r) for r in records() if r["batch"] == batch]
    return jsonify(batch=batch, files=sorted(found, key=lambda r: r["name"]))


@app.get("/api/files/<file_id>/content")
@need("uploader", "viewer")
def content(file_id):
    return send_file(record_of(file_id)["path"], mimetype="text/plain", as_attachment=True, download_name="content.txt")


@app.get("/api/marker")
@need("uploader", "viewer")
def marker():
    """教材の観察用。保存先の外に置いた目印のフォルダーの中身を返す。"""
    entries = [{"name": str(p.relative_to(MARKER_DIR)), "sha256": hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else None}
               for p in sorted(MARKER_DIR.rglob("*"))]
    return jsonify(entries=entries)


def legacy_upload():
    return receive()


for number, path in enumerate(LEGACY_PATHS):
    app.add_url_rule(path, f"legacy_{number}", legacy_upload, methods=["POST"])
