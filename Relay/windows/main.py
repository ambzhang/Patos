"""Console entry point for the single-file Windows distribution."""
import sys

for stream in (sys.stdout, sys.stderr):
    if stream:
        stream.reconfigure(encoding="utf-8", errors="replace", newline="\n")
if sys.stdin:
    sys.stdin.reconfigure(encoding="utf-8-sig")
from portable_relay import main

if len(sys.argv) == 1 and sys.stdin and sys.stdin.isatty():
    print("Patos 局域网中继 · Windows x64")
    if input("为当前用户安装 patos 命令并配置桌面连接器？[Y/N] ").strip().lower() == "y":
        result = main(["install"])
        input("按回车退出。")
        raise SystemExit(result)
    raise SystemExit(0)
raise SystemExit(main())
