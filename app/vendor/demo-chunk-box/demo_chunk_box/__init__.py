"""demo-chunk-box：分割して送られたファイルを組み立てる部品（教材用の架空の部品。開発は終了）。

実在の部品のコードではない。教材のために、最小の処理だけを自作した。
"""
import os

__version__ = "1.4.2"


def save_chunk(root, batch, chunk_key, file_name, part, parts, stream):
    """分割の1つを受け取る。全部そろったら1つのファイルに組み立てて、その場所を返す。そろうまでは None。"""
    folder = os.path.join(root, batch)
    parts_dir = os.path.join(folder, chunk_key)
    os.makedirs(parts_dir, exist_ok=True)
    stream.save(os.path.join(parts_dir, f"part-{part:04d}"))

    pieces = [os.path.join(parts_dir, f"part-{n:04d}") for n in range(1, parts + 1)]
    if not all(os.path.exists(p) for p in pieces):
        return None

    target = os.path.join(folder, file_name)
    with open(target, "wb") as out:
        for piece in pieces:
            with open(piece, "rb") as f:
                out.write(f.read())
    for piece in pieces:
        os.remove(piece)
    if not os.listdir(parts_dir):
        os.rmdir(parts_dir)
    return target
