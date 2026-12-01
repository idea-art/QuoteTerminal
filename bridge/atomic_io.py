#!/usr/bin/env python3
"""桥接文件的原子写工具。

背景：App 通过目录监视感知 bridge.json 变化。若用 write_text 原地覆盖，
监听方可能读到半写 JSON；若用 tmp + os.replace，则始终读到完整文件。
所有会被 App 或其他进程读取的文件统一走这里写入。
"""
import json
import os
from pathlib import Path


def atomic_write_text(path: Path, text: str, encoding: str = "utf-8") -> None:
    """同目录临时文件写入后原子替换，避免半写与跨设备 rename 失败。"""
    path = Path(path)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(text, encoding=encoding)
    os.replace(tmp, path)


def atomic_write_json(path: Path, obj, compact: bool = False) -> None:
    """原子写 JSON。compact=True 时无缩进（App 热更新热路径用）。"""
    text = (
        json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
        if compact
        else json.dumps(obj, ensure_ascii=False, indent=2)
    )
    atomic_write_text(path, text)


def read_json(path: Path, default=None):
    """读 JSON；文件缺失或损坏时返回 default，不抛异常。"""
    path = Path(path)
    if not path.exists():
        return default
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default
