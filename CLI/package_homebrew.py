#!/usr/bin/env python3
"""生成 LiveFrame 的 Homebrew 发布包和安装配方。"""

import argparse
import gzip
import hashlib
import io
import re
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def make_archive(path):
    launcher = (ROOT / "liveframe.py").read_bytes()
    # Use the Python supplied by Apple's Command Line Tools regardless of PATH.
    launcher = b"#!/usr/bin/python3\n" + launcher.split(b"\n", 1)[1]
    files = {"liveframe.py": launcher}
    for name in ("CLI/Export.swift", "LiveFrame/Sources/Core.swift", "LiveFrame/Sources/Enhancer.m",
                 "LiveFrame/Sources/Enhancer.h", "LiveFrame/Sources/Bridging.h"):
        files[name] = (ROOT / name).read_bytes()
    with path.open("wb") as raw:
        with gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0) as compressed:
            with tarfile.open(fileobj=compressed, mode="w") as archive:
                for name, data in files.items():
                    entry = tarfile.TarInfo(name)
                    entry.mode = 0o755 if name == "liveframe.py" else 0o644
                    entry.size = len(data)
                    archive.addfile(entry, io.BytesIO(data))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", help="发布版本，例如 0.1.0")
    parser.add_argument("--repository", metavar="OWNER/homebrew-liveframe",
                        help="GitHub tap 仓库，省略时生成供本机安装测试的配方")
    args = parser.parse_args()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", args.version):
        parser.error("版本号格式为 主版本.次版本.修订号，例如 0.1.0")
    if args.repository and not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9-]*/homebrew-[A-Za-z0-9_-]+", args.repository):
        parser.error("--repository 需要 GitHub 仓库名，例如 OWNER/homebrew-liveframe")

    directory = ROOT / "build" / "homebrew" / args.version
    cask = directory / "Casks" / "liveframe.rb"
    cask.parent.mkdir(parents=True, exist_ok=True)
    archive = directory / f"liveframe-{args.version}-macos-arm64.tar.gz"
    if args.repository:
        homepage = f"https://github.com/{args.repository}"
        url = f"{homepage}/releases/download/v{args.version}/{archive.name}"
    else:
        homepage = directory.as_uri()
        url = archive.as_uri()

    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        staged = Path(tmp) / archive.name
        make_archive(staged)
        checksum = hashlib.sha256(staged.read_bytes()).hexdigest()
        staged_cask = Path(tmp) / "liveframe.rb"
        staged_cask.write_text(f'''cask "liveframe" do
  version "{args.version}"
  sha256 "{checksum}"

  url "{url}"
  name "LiveFrame"
  desc "Upscale video and interpolate to 60 fps with Apple VideoToolbox"
  homepage "{homepage}"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  binary "liveframe.py", target: "liveframe"
end
''', encoding="utf-8")
        staged.replace(archive)
        staged_cask.replace(cask)
    print(archive)
    print(cask)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as exc:
        sys.exit(f"打包失败：{exc}")
