#!/usr/bin/env python3
"""将整段视频超分至宽高各 2 倍，补帧到 60 fps，并保留原声导出 MP4。"""

import argparse
import ctypes
import errno
import hashlib
import os
import platform
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent
SOURCES = ROOT / "LiveFrame" / "Sources"
ENTRY = ROOT / "CLI" / "Export.swift"


def native_engine():
    if sys.platform != "darwin" or int(platform.mac_ver()[0].split(".")[0]) < 26:
        raise ValueError("苹果原生超分引擎需要 macOS 26 或更高版本。")

    arch = platform.machine()
    digest = hashlib.sha256(arch.encode())
    inputs = (Path(__file__), ENTRY, SOURCES / "Core.swift", SOURCES / "Enhancer.m",
              SOURCES / "Enhancer.h", SOURCES / "Bridging.h")
    for source in inputs:
        digest.update(source.read_bytes())
    cache = Path.home() / "Library" / "Caches" / "LiveFrame" / "cli"
    engine = cache / ("export-" + digest.hexdigest()[:20])
    if engine.is_file():
        return engine

    if shutil.which("xcrun") is None:
        raise ValueError("编译引擎需要 Xcode 命令行工具和 macOS 26 或更新的 SDK。")
    print("正在编译 LiveFrame 导出引擎…", file=sys.stderr)
    cache.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        obj = Path(tmp) / "Enhancer.o"
        binary = Path(tmp) / "export"
        target = ["-target", f"{arch}-apple-macosx26.0"]
        xcrun = ["xcrun", "--sdk", "macosx"]
        subprocess.run(xcrun + ["clang", *target, "-O2", "-fobjc-arc",
                                "-Wno-deprecated-declarations", "-c", SOURCES / "Enhancer.m",
                                "-o", obj], check=True)
        subprocess.run(xcrun + ["swiftc", *target, "-swift-version", "5", "-O",
                                "-import-objc-header", SOURCES / "Bridging.h",
                                ENTRY, SOURCES / "Core.swift", obj, "-framework", "VideoToolbox",
                                "-framework", "CoreImage", "-framework", "Metal",
                                "-framework", "CoreVideo", "-o", binary], check=True)
        os.replace(binary, engine)
    return engine


def publish(staged, output, auto_name):
    # Darwin renamex_np with RENAME_EXCL publishes atomically, including when
    # two exports finish at once. Only a complete MP4 becomes visible.
    libc = ctypes.CDLL(None, use_errno=True)
    rename = libc.renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    candidate = output
    index = 1
    rename_excl = 0x00000004  # Darwin sys/stdio.h
    while rename(os.fsencode(staged), os.fsencode(candidate), rename_excl) != 0:
        code = ctypes.get_errno()
        if code != errno.EEXIST:
            raise OSError(code, os.strerror(code), str(candidate))
        if not auto_name:
            raise ValueError(f"输出文件已存在：{candidate}")
        index += 1
        candidate = output.with_name(f"{output.stem}_{index}.mp4")
    return candidate


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, metavar="INPUT.mp4", help="输入视频")
    parser.add_argument("-o", "--output", type=Path, help="指定输出 MP4 的路径")
    parser.add_argument("--iphone-look", action="store_true", help="开启 iPhone 拍摄质感")
    args = parser.parse_args()

    source = args.input.expanduser().absolute()
    if not source.is_file():
        raise ValueError(f"找不到输入文件：{source}")
    output = (args.output.expanduser().absolute() if args.output
              else source.with_name(f"{source.stem}_增强.mp4"))
    if output.suffix.lower() != ".mp4":
        raise ValueError("输出文件名需要以 .mp4 结尾。")
    if args.output and os.path.lexists(output):
        raise ValueError(f"输出文件已存在：{output}")

    engine = native_engine()
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".liveframe-", dir=output.parent) as tmp:
        video = Path(tmp) / "video.mov"
        staged = Path(tmp) / "export.mp4"
        command = [engine, source, video, staged]
        if args.iphone_look:
            command.append("--iphone-look")
        subprocess.run(command, check=True)
        print(publish(staged, output, auto_name=args.output is None))


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except subprocess.CalledProcessError as exc:
        if exc.cmd[0] == "xcrun":
            print("引擎编译失败，请检查 Xcode 命令行工具及 macOS SDK 版本（需要 26 或更新）。",
                  file=sys.stderr)
        elif exc.returncode < 0:
            print(f"导出进程被信号 {-exc.returncode} 中断。", file=sys.stderr)
        sys.exit(1)
    except (OSError, ValueError) as exc:
        sys.exit(f"LiveFrame：{exc}")
