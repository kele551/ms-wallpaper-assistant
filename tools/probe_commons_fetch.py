# -*- coding: utf-8 -*-
r"""探测：桌面壁纸的万象/随拍都走 Wikimedia Commons 的 generator=search 接口，
拿 requests（等价程序里的 .NET 栈）、curl_cffi（Chrome 指纹）、Scrapling 隐身档各打一遍，
看有没有「只有伪装指纹才过得去」的情况，顺便压一串看会不会被限流。

跑法（用装了 scrapling 的那套解释器）：
  & "F:\AgentWorkspace\toolchain\python\envs\default\Scripts\python.exe" -X utf8 tools\probe_commons_fetch.py
"""
import json
import sys
import time
from urllib.parse import quote

API = ("https://commons.wikimedia.org/w/api.php?action=query&generator=search"
       "&gsrsearch={q}&gsrnamespace=6&gsrlimit=50&gsroffset={off}"
       "&prop=imageinfo&iiprop=url%7Cmime%7Csize&iiurlwidth=2560&format=json")
UA = "MSWallpaperAssistant/2.5.5 (https://github.com/kele551/ms-wallpaper-assistant)"
QUERIES = ["city skyline night", "street scene city", "architecture facade"]


def url(q, off=0):
    return API.format(q=quote(q), off=off)


def count_pages(text):
    try:
        d = json.loads(text)
    except Exception:
        return "非JSON"
    pages = ((d.get("query") or {}).get("pages") or {})
    return f"页{len(pages)}"


def one(fn, u):
    t0 = time.time()
    try:
        status, body, extra = fn(u)
        return status, int((time.time() - t0) * 1000), len(body or ""), count_pages(body or ""), extra
    except Exception as e:
        return "ERR", int((time.time() - t0) * 1000), 0, type(e).__name__ + ":" + str(e)[:50], ""


def run_requests(u):
    import requests
    r = requests.get(u, headers={"User-Agent": UA}, timeout=25, proxies={"http": "", "https": ""})
    return r.status_code, r.text, r.headers.get("retry-after", "")


def run_cffi(u):
    from curl_cffi import requests as creq
    r = creq.get(u, headers={"User-Agent": UA}, timeout=25, impersonate="chrome124")
    return r.status_code, r.text, r.headers.get("retry-after", "")


def run_stealth(u):
    from scrapling.fetchers import StealthyFetcher
    r = StealthyFetcher.fetch(u, headless=True, network_idle=False, timeout=60000)
    body = r.body if isinstance(r.body, str) else (r.body or b"").decode("utf-8", "ignore")
    return r.status, body, ""


def main():
    print("Python", sys.version.split()[0])
    for q in QUERIES:
        u = url(q)
        for name, fn in (("requests", run_requests), ("curl_cffi", run_cffi)):
            st, ms, n, kind, extra = one(fn, u)
            print(f"{q:24s} {name:10s} {str(st):>4} {ms:>6}ms {n:>7}B {kind:10s} {extra}")
        print()

    u = url(QUERIES[0])
    print("压 8 连（同一 URL，看会不会被限流）：")
    for i in range(8):
        st, ms, n, kind, extra = one(run_requests, u)
        print(f"  #{i+1} requests {str(st):>4} {ms:>6}ms {n:>7}B {kind} {extra}")

    print("\n隐身浏览器档（只跑 1 次，慢是正常的）：")
    st, ms, n, kind, extra = one(run_stealth, u)
    print(f"  scrapling stealth {str(st):>4} {ms:>6}ms {n:>7}B {kind}")


if __name__ == "__main__":
    main()
