#!/usr/bin/env python3
# ============================================================
#  JoeVPN v1.5.4  —  panel.py  网页管理面板
#
#  不要直接跑这个文件，用： bash panel.sh
#  只监听 127.0.0.1，外网和代理用户都连不上；在 Mac 上用 SSH 隧道打开。
#  所有操作都是调用 user.sh / stats.sh / systemctl，和命令行完全一样。
# ============================================================
import argparse
import html
import os
import re
import secrets
import subprocess
import threading
import time
import urllib.parse
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer

ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
NAME_RE = re.compile(r"^[a-z][a-z0-9_]{0,15}$")
IP_RE = re.compile(r"^(25[0-5]|2[0-4]\d|1?\d?\d)(\.(25[0-5]|2[0-4]\d|1?\d?\d)){3}$")
MONTH_RE = re.compile(r"^\d{4}-\d{2}$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
TRAFFIC_DIR = "/var/lib/joevpn/traffic"

ARGS = None
CSRF = secrets.token_urlsafe(24)
STATE = {"last": time.time(), "flash": None, "collected": 0.0}
LOCK = threading.Lock()
SRV = None


# ---------------- 读数据 ----------------
def run(cmd, timeout=240):
    try:
        p = subprocess.run(cmd, cwd=ARGS.dir, capture_output=True, text=True, timeout=timeout)
        out = (p.stdout or "") + (p.stderr or "")
        return p.returncode, ANSI.sub("", out).strip()
    except subprocess.TimeoutExpired:
        return 124, "超时了（超过 %d 秒）。到 SSH 里跑 bash user.sh list 看看状态。" % timeout


def conf():
    keys = ["OWNER_NAME", "ENABLE_SUB_SERVER", "BLOCK_PRIVATE", "ENABLE_TRAFFIC_STATS", "OWNER_BIND_IP", "EXPIRE_TZ", "SUB_PORT"]
    script = "set +u; source ./config.conf >/dev/null 2>&1; " + " ".join(
        'printf "%%s\\n" "${%s-}";' % k for k in keys)
    _, out = run(["bash", "-c", script], timeout=20)
    vals = (out.split("\n") + [""] * len(keys))[: len(keys)]
    c = dict(zip(keys, vals))
    c["OWNER_NAME"] = c["OWNER_NAME"] or "joe"
    c["EXPIRE_TZ"] = c["EXPIRE_TZ"] or "Asia/Shanghai"
    c["SUB_PORT"] = c["SUB_PORT"] or "6060"
    return c


def today(c):
    """今天的日期（和 user.sh 一样按 EXPIRE_TZ，默认北京时间）"""
    try:
        from zoneinfo import ZoneInfo
        return datetime.now(ZoneInfo(c["EXPIRE_TZ"])).date()
    except Exception:
        return datetime.now(timezone(timedelta(hours=8))).date()


def users(c):
    lst = [{"name": c["OWNER_NAME"], "bind": c["OWNER_BIND_IP"], "owner": True, "on": True, "exp": ""}]
    path = os.path.join(ARGS.dir, "users.conf")
    if os.path.isfile(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                p = line.split()
                if not p or p[0].startswith("#") or len(p) < 7:
                    continue
                lst.append({"name": p[0], "bind": "" if p[6] == "-" else p[6], "owner": False,
                            "on": (p[7] if len(p) > 7 else "on") == "on",
                            "exp": p[8] if len(p) > 8 and p[8] != "-" else ""})
    return lst


LAND_DEFAULT = "mytvsuper.com tvb.com viu.tv viu.com nowe.com now.com rthk.hk"


def landing():
    """读 landing.conf（用 bash 读，和 user.sh 一致）"""
    path = os.path.join(ARGS.dir, "landing.conf")
    if not os.path.isfile(path):
        return None
    keys = ["LAND_ENABLED", "LAND_NAME", "LAND_LINK", "LAND_DOMAINS"]
    script = "set +u; source ./landing.conf >/dev/null 2>&1; " + " ".join(
        'printf "%%s\\n" "${%s-}";' % k for k in keys)
    _, out = run(["bash", "-c", script], timeout=20)
    v = dict(zip(keys, (out.split("\n") + [""] * 4)[:4]))
    try:
        u = urllib.parse.urlsplit(v["LAND_LINK"])
        v["server"] = "%s:%s" % (u.hostname, u.port)
    except ValueError:
        v["server"] = "?"
    v["on"] = v["LAND_ENABLED"] == "1"
    v["domains"] = (v["LAND_DOMAINS"] or LAND_DEFAULT).split()
    return v


AI_ID_RE = re.compile(r"^[a-z][a-z0-9]{0,9}$")


def ai_state():
    """读每人 AI 出口（user.sh ai dump，不含凭据）"""
    st = {"domains": [], "exits": [], "assign": {}}
    rc, out = run(["bash", "user.sh", "ai", "dump"], timeout=30)
    if rc != 0:
        return st
    for line in out.split("\n"):
        p = line.split("\t")
        if p[0] == "D" and len(p) > 1:
            st["domains"] = p[1].split()
        elif p[0] == "X" and len(p) >= 10:
            st["exits"].append({"id": p[1], "name": p[2], "kind": p[3], "label": p[4],
                                "ip": "" if p[5] == "-" else p[5], "hold": p[6] == "1",
                                "seen": "" if p[7] == "-" else p[7], "checked": "" if p[8] == "-" else p[8],
                                "users": p[9].split()})
        elif p[0] == "U" and len(p) >= 4:
            st["assign"][p[1]] = {"exit": p[2], "since": "" if p[3] == "-" else p[3],
                                  "udp": (p[4] if len(p) > 4 else "1") != "0"}
    return st


def months():
    try:
        m = sorted((f[:-4] for f in os.listdir(TRAFFIC_DIR) if f.endswith(".tsv")), reverse=True)
    except OSError:
        m = []
    cur = time.strftime("%Y-%m")
    if cur not in m:
        m.insert(0, cur)
    return m


def traffic(month):
    if month == time.strftime("%Y-%m") and time.time() - STATE["collected"] > 60:
        run(["bash", "stats.sh", "--collect"], timeout=60)   # 先把最新计数收进文件
        STATE["collected"] = time.time()
    t = {}
    try:
        with open(os.path.join(TRAFFIC_DIR, month + ".tsv"), encoding="utf-8") as f:
            for line in f:
                p = line.split()
                if len(p) == 3 and not p[0].startswith("#"):
                    t[p[0]] = (int(float(p[1])), int(float(p[2])))
    except OSError:
        pass
    return t


def sub_info(name):
    d = os.path.join(ARGS.dir, "clients", name)
    info = {"url": "", "b64": "", "links": ""}
    try:
        with open(os.path.join(d, "subscribe.txt"), encoding="utf-8") as f:
            lines = f.read().split("\n")
            info["url"] = lines[0].strip() if lines else ""
            info["b64"] = lines[1].strip() if len(lines) > 1 else ""
    except OSError:
        pass
    try:
        with open(os.path.join(d, "links.txt"), encoding="utf-8") as f:
            info["links"] = f.read().strip()
    except OSError:
        pass
    return info


def qr_svg(text):
    if not text:
        return ""
    try:
        p = subprocess.run(["qrencode", "-t", "SVG", "-m", "2", "-s", "6", "-o", "-", text],
                           capture_output=True, text=True, timeout=10)
        svg = p.stdout
        i = svg.find("<svg")
        return svg[i:] if i >= 0 else ""
    except (OSError, subprocess.TimeoutExpired):
        return ""


def enabled(unit):
    return subprocess.run(["systemctl", "is-enabled", "--quiet", unit],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def active(unit):
    return subprocess.run(["systemctl", "is-active", "--quiet", unit],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0


def human(n):
    n = float(n)
    for u in ["B", "KB", "MB", "GB", "TB"]:
        if n < 1024 or u == "TB":
            return ("%.0f %s" if u == "B" else "%.2f %s") % (n, u)
        n /= 1024


# ---------------- 页面 ----------------
CSS = """
:root{--sap:#0F52BA;--sap-d:#0B3D8C;--sap-l:#E8F0FC;--sil:#C0C6CF;--sil-l:#EEF1F4;--sil-d:#8A929E;
--ink:#1E2733;--ok:#1F8A5B;--bad:#B3261E}
*{box-sizing:border-box}body{margin:0;font:14px/1.55 -apple-system,"PingFang SC","Helvetica Neue",sans-serif;
color:var(--ink);background:linear-gradient(180deg,#F5F7F9,#E6EAEE);min-height:100vh}
header{background:linear-gradient(135deg,var(--sap-d),var(--sap));color:#fff;padding:18px 28px;
display:flex;align-items:center;gap:18px;flex-wrap:wrap;box-shadow:0 2px 10px rgba(11,61,140,.25)}
header h1{font-size:19px;margin:0;font-weight:600;letter-spacing:.5px}
header .sub{color:#D7DEE8;font-size:12px}
.chip{display:inline-flex;align-items:center;gap:6px;background:rgba(255,255,255,.14);
border:1px solid rgba(255,255,255,.28);border-radius:20px;padding:3px 11px;font-size:12px}
.dot{width:8px;height:8px;border-radius:50%;background:#9AA3AE}.dot.on{background:#5BE3A1}
.grow{flex:1}
main{max-width:1180px;margin:22px auto;padding:0 20px;display:grid;grid-template-columns:1.25fr 1fr;gap:20px}
@media(max-width:900px){main{grid-template-columns:1fr}}
.card{background:#fff;border:1px solid var(--sil);border-radius:12px;padding:18px 20px;
box-shadow:0 1px 3px rgba(30,39,51,.06)}
.card h2{font-size:15px;margin:0 0 12px;color:var(--sap-d);display:flex;align-items:center;gap:10px}
table{width:100%;border-collapse:collapse}
th{font-size:12px;font-weight:500;color:var(--sil-d);text-align:left;padding:6px 8px;border-bottom:1px solid var(--sil)}
td{padding:9px 8px;border-bottom:1px solid var(--sil-l);vertical-align:middle}
td.num,th.num{text-align:right;font-variant-numeric:tabular-nums}
tr.sel td{background:var(--sap-l)}
tr.total td{font-weight:600;border-top:1px solid var(--sil);border-bottom:none}
a{color:var(--sap);text-decoration:none}a:hover{text-decoration:underline}
.tag{font-size:11px;background:var(--sil-l);border:1px solid var(--sil);color:var(--sil-d);border-radius:4px;padding:0 5px;margin-left:6px}
button,.btn{font:inherit;font-size:13px;border-radius:7px;padding:5px 12px;cursor:pointer;
border:1px solid var(--sap);background:var(--sap);color:#fff}
button:hover{background:var(--sap-d)}
button.ghost{background:#fff;color:var(--sap)}button.ghost:hover{background:var(--sap-l)}
button.danger{background:#fff;color:var(--bad);border-color:#E3B4B0}button.danger:hover{background:#FCEDEC}
button.light{background:rgba(255,255,255,.95);color:var(--sap-d);border-color:#fff}
form.inline{display:inline}
input,select{font:inherit;border:1px solid var(--sil);border-radius:7px;padding:5px 9px;background:#fff}
input:focus,select:focus{outline:2px solid var(--sap-l);border-color:var(--sap)}
.row{display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.hint{color:var(--sil-d);font-size:12px}
.flash{grid-column:1/-1;border-radius:10px;padding:12px 16px;border:1px solid}
.flash.ok{background:#EAF6F0;border-color:#9FD3B8}.flash.err{background:#FCEDEC;border-color:#E3B4B0}
.flash pre{max-height:220px;overflow:auto;background:rgba(255,255,255,.7);padding:8px;border-radius:6px;font-size:12px;white-space:pre-wrap}
.qr{display:flex;justify-content:center;padding:10px;background:#fff;border:1px solid var(--sil-l);border-radius:10px}
.qr svg{width:240px;height:240px}
.field{margin:12px 0}.field label{font-size:12px;color:var(--sil-d);display:block;margin-bottom:4px}
.copy{display:flex;gap:6px}.copy input{flex:1;font-family:ui-monospace,Menlo,monospace;font-size:12px;background:var(--sil-l)}
details{margin-top:12px}summary{cursor:pointer;color:var(--sap);font-size:13px}
details pre{font-size:11px;white-space:pre-wrap;word-break:break-all;background:var(--sil-l);padding:10px;border-radius:8px;max-height:260px;overflow:auto}
.warn{background:#FFF6E5;border:1px solid #F1D39A;border-radius:8px;padding:8px 12px;font-size:13px;margin:10px 0}
.empty{color:var(--sil-d);text-align:center;padding:40px 0}
footer{text-align:center;color:var(--sil-d);font-size:12px;padding:10px 0 30px}
footer form{margin-left:8px}
.st{font-size:11px;border-radius:10px;padding:1px 8px;border:1px solid;white-space:nowrap}
.st.on{color:var(--ok);background:#EAF6F0;border-color:#9FD3B8}
.st.off{color:var(--sil-d);background:var(--sil-l);border-color:var(--sil)}
.st.soon{color:#9A6700;background:#FFF6E5;border-color:#F1D39A}
tr.off td{color:var(--sil-d)}tr.off td b{color:var(--sil-d)}
button.mini{font-size:12px;padding:2px 9px}
.box{border:1px solid var(--sil-l);background:#FAFBFC;border-radius:10px;padding:10px 12px;margin:12px 0}
.box h3{font-size:13px;margin:0 0 8px;color:var(--sap-d);font-weight:600}
.wide{grid-column:1/-1}
textarea{font:12px/1.5 ui-monospace,Menlo,monospace;border:1px solid var(--sil);border-radius:7px;padding:7px 9px;width:100%;resize:vertical}
textarea:focus{outline:2px solid var(--sap-l);border-color:var(--sap)}
.doms{display:flex;flex-wrap:wrap;gap:6px;margin:6px 0}
.doms span{font:12px ui-monospace,Menlo,monospace;background:var(--sap-l);color:var(--sap-d);border-radius:6px;padding:2px 8px}
.st.bad{color:var(--bad);background:#FCEDEC;border-color:#E3B4B0}
tr.hold td{background:#FDF3F2}
.alarm{border:1px solid #E3B4B0;background:#FCEDEC;border-radius:8px;padding:10px 12px;color:#7A1C15}
.tag.ai{background:var(--sap-l);border-color:#B7CBEF;color:var(--sap-d)}.tag.aihold{background:#FCEDEC;border-color:#E3B4B0;color:var(--bad)}
.ipbig{font:600 14px ui-monospace,Menlo,monospace;color:var(--sap-d)}.ipbig.dim{color:var(--sil-d);font-weight:400}
table.aimap td{padding:11px 8px}
.cols{display:grid;grid-template-columns:1fr 1fr;gap:18px}@media(max-width:900px){.cols{grid-template-columns:1fr}}
"""

JS = """
function cp(id,btn){const el=document.getElementById(id);el.select();
navigator.clipboard.writeText(el.value).then(()=>{const t=btn.textContent;btn.textContent='已复制';
setTimeout(()=>btn.textContent=t,1200)},()=>document.execCommand('copy'));}
function busy(f,msg){if(msg&&!confirm(msg))return false;
f.querySelectorAll('button').forEach(b=>{b.disabled=true;b.textContent='处理中…'});return true;}
"""


def e(s):
    return html.escape(str(s), quote=True)


def status(u, tday):
    """(css 类, 文字, 到期提示)"""
    if u["owner"]:
        return "on", "启用", ""
    if not u["on"]:
        if u["exp"] and u["exp"] < tday.isoformat():
            return "off", "已到期", ""
        return "off", "停用", ""
    if u["exp"]:
        left = (datetime.strptime(u["exp"], "%Y-%m-%d").date() - tday).days
        if left <= 3:
            return "soon", "启用", "今天最后一天" if left == 0 else "还剩 %d 天" % (left + 1)
    return "on", "启用", ""


def form(op, name, label, cls="", confirm="", extra=""):
    c = ' onsubmit="return busy(this,%s)"' % (e('"%s"' % confirm) if confirm else "null")
    return ('<form class="inline" method="post" action="/action"%s>'
            '<input type="hidden" name="csrf" value="%s"><input type="hidden" name="op" value="%s">'
            '<input type="hidden" name="name" value="%s">%s<button class="%s">%s</button></form>'
            % (c, CSRF, e(op), e(name), extra, cls, e(label)))


def page(q):
    c = conf()
    us = users(c)
    names = [u["name"] for u in us]
    ms = months()
    month = q.get("m", [ms[0]])[0]
    if not MONTH_RE.match(month):
        month = ms[0]
    sel = q.get("u", [""])[0]
    if sel not in names:
        sel = ""
    t = traffic(month)
    tday = today(c)
    A = ai_state()
    axs = {x["id"]: x for x in A["exits"]}
    n_on = sum(1 for u in us if u["on"])
    sb_on, sub_on = active("sing-box"), active("joevpn-sub")
    sub_boot = enabled("joevpn-sub")
    sub_enabled = c["ENABLE_SUB_SERVER"] != "0"

    h = ['<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8">'
         '<meta name="viewport" content="width=device-width,initial-scale=1">'
         '<title>JoeVPN 管理面板</title><style>%s</style><script>%s</script></head><body>' % (CSS, JS)]

    # 顶栏
    h.append('<header><div><h1>JoeVPN 管理面板</h1><div class="sub">%s · 共 %d 人，%d 人启用</div></div>'
             % (e(os.uname().nodename), len(us), n_on))
    h.append('<span class="chip"><span class="dot %s"></span>sing-box %s</span>'
             % ("on" if sb_on else "", "运行中" if sb_on else "没在运行"))
    if sub_enabled:
        h.append('<span class="chip"><span class="dot %s"></span>%s 订阅：%s</span>'
                 % ("on" if sub_on else "", e(c["SUB_PORT"]),
                    "开着" if sub_on else ("关着，但重启后会自己开" if sub_boot else "关着")))
        if sub_on or sub_boot:
            h.append(form("sub_stop", "", "关闭 %s" % c["SUB_PORT"], "light"))
        if not sub_on:
            h.append(form("sub_start", "", "打开 %s" % c["SUB_PORT"], "light"))
    h.append('<span class="grow"></span><a class="chip" href="/?m=%s%s" style="color:#fff">刷新</a></header>'
             % (e(month), "&u=" + e(sel) if sel else ""))

    h.append("<main>")
    fl, STATE["flash"] = STATE.get("flash"), None    # 操作结果只显示一次
    if fl:
        ok, title, out = fl
        h.append('<div class="flash %s"><b>%s</b>%s</div>' % (
            "ok" if ok else "err", e(title),
            ("<details%s><summary>详细输出</summary><pre>%s</pre></details>"
             % ("" if ok else " open", e(out))) if out else ""))
    if c["BLOCK_PRIVATE"] == "0":
        h.append('<div class="flash err"><b>注意：config.conf 里 BLOCK_PRIVATE=0，'
                 '代理用户也能连到本面板。建议改回 1 并重跑 install.sh。</b></div>')

    # 左：用户列表
    h.append('<section class="card"><h2>用户和流量<span class="grow"></span>'
             '<form method="get" class="row"><input type="hidden" name="u" value="%s">'
             '<select name="m" onchange="this.form.submit()">%s</select></form></h2>'
             % (e(sel), "".join('<option%s>%s</option>' % (" selected" if m == month else "", e(m)) for m in ms)))
    h.append('<table><tr><th>用户</th><th>状态</th><th>到期</th><th class="num">上传</th><th class="num">下载</th>'
             '<th class="num">合计</th><th></th></tr>')
    tu = td = 0
    for u in us:
        up, dn = t.get(u["name"], (0, 0))
        tu += up
        td += dn
        cls, label, tip = status(u, tday)
        if u["owner"]:
            sw = ""
        elif u["on"]:
            sw = form("off", u["name"], "停用", "ghost mini", "停用 %s？他马上连不上，凭据保留，之后可以再启用。" % u["name"])
        else:
            sw = form("on", u["name"], "启用", "mini")
        rowcls = " ".join(x for x in ("sel" if u["name"] == sel else "", "" if u["on"] else "off") if x)
        h.append('<tr class="%s"><td><a href="/?u=%s&m=%s"><b>%s</b></a>%s%s</td>'
                 '<td><span class="st %s">%s</span> %s</td><td>%s%s</td>'
                 '<td class="num">%s</td><td class="num">%s</td><td class="num">%s</td>'
                 '<td class="num"><a href="/?u=%s&m=%s">详情 ›</a></td></tr>'
                 % (rowcls, e(u["name"]), e(month), e(u["name"]),
                    '<span class="tag">机主</span>' if u["owner"] else "",
                    ('<span class="tag">%s</span>' % e(u["bind"]) if u["bind"] else "") + ai_tag(u["name"], A, axs),
                    cls, label, sw, e(u["exp"] or "—"),
                    '<div class="hint">%s</div>' % e(tip) if tip else "",
                    human(up), human(dn), human(up + dn), e(u["name"]), e(month)))
    for name, (up, dn) in sorted(t.items()):          # 已删除但这个月有数据的
        if name in names:
            continue
        tu += up
        td += dn
        h.append('<tr class="off"><td>%s<span class="tag">已删除</span></td><td></td><td></td><td class="num">%s</td>'
                 '<td class="num">%s</td><td class="num">%s</td><td></td></tr>'
                 % (e(name), human(up), human(dn), human(up + dn)))
    h.append('<tr class="total"><td>全部</td><td></td><td></td><td class="num">%s</td><td class="num">%s</td>'
             '<td class="num">%s</td><td></td></tr></table>' % (human(tu), human(td), human(tu + td)))
    if c["ENABLE_TRAFFIC_STATS"] == "0":
        h.append('<p class="hint">流量统计已关闭（ENABLE_TRAFFIC_STATS=0）。</p>')
    else:
        h.append('<p class="hint">统计的是 VPS 和外网之间的流量，最多滞后 5 分钟；每月 1 号从 0 开始。'
                 '整台机器的额度以 KiwiVM 为准。</p>')

    # 加朋友
    h.append('<h2 style="margin-top:22px">加朋友</h2>'
             '<form method="post" action="/action" class="row" onsubmit="return busy(this,null)">'
             '<input type="hidden" name="csrf" value="%s"><input type="hidden" name="op" value="add">'
             '<input name="name" placeholder="名字，如 alice" required pattern="[a-z][a-z0-9_]{0,15}" '
             'title="小写字母开头，小写字母/数字/下划线，最长 16 位" style="width:190px">'
             '<input name="ip" placeholder="出口 IP（可不填）" style="width:150px" '
             'pattern="[0-9.]*" title="不填 = 用本机默认 IP">'
             '<label class="hint">用到 <input type="date" name="exp" min="%s" title="不填 = 不限期"></label>'
             '<button>添加</button></form>'
             '<p class="hint">名字：小写字母开头，可用小写字母、数字、下划线，最长 16 位。到期日不填 = 不限期，'
             '填了就是能用到那天为止（含当天，%s 时间），之后服务器自动停用。<br>'
             '添加 / 删除 / 停用 / 启用 / 换凭据时 sing-box 会重载，所有人断一两秒。</p></section>'
             % (CSRF, tday.isoformat(), e(c["EXPIRE_TZ"])))

    # 右：选中用户
    h.append('<section class="card">')
    if not sel:
        h.append('<div class="empty">在左边点一个用户，<br>这里显示他的二维码和订阅链接</div>')
    else:
        u = next(x for x in us if x["name"] == sel)
        info = sub_info(sel)
        h.append('<h2>%s%s</h2>' % (e(sel), '<span class="tag">机主</span>' if u["owner"] else ""))
        if not u["owner"]:
            cls, label, tip = status(u, tday)
            h.append('<div class="box"><h3>状态和期限</h3><div class="row">'
                     '<span class="st %s">%s</span>%s<span class="grow"></span>%s</div>'
                     % (cls, label, ' <span class="hint">%s</span>' % e(tip) if tip else "",
                        form("off", sel, "停用", "ghost", "停用 %s？他马上连不上，凭据保留，之后可以再启用。" % sel)
                        if u["on"] else form("on", sel, "启用")))
            h.append('<form method="post" action="/action" class="row" style="margin-top:10px" '
                     'onsubmit="return busy(this,null)">'
                     '<input type="hidden" name="csrf" value="%s"><input type="hidden" name="op" value="expire">'
                     '<input type="hidden" name="name" value="%s">'
                     '<label class="hint">用到</label><input type="date" name="exp" value="%s" min="%s">'
                     '<button class="ghost">保存到期日</button></form>'
                     % (CSRF, e(sel), e(u["exp"] if u["exp"] >= tday.isoformat() else ""), tday.isoformat()))
            if u["exp"]:
                h.append('<div class="row" style="margin-top:6px">%s<span class="hint">当前：用到 %s（含当天）</span></div>'
                         % (form("expire", sel, "改成不限期", "ghost mini", extra='<input type="hidden" name="exp" value="-">'),
                            e(u["exp"])))
            else:
                h.append('<p class="hint" style="margin:6px 0 0">当前不限期。</p>')
            h.append('</div>')
            if not u["on"]:
                h.append('<div class="warn">已停用：下面的订阅链接现在打不开（404），节点也连不上。'
                         '点「启用」后原链接恢复，对方不用重新导入。</div>')
        h.append('<h2 style="margin-top:14px">订阅</h2>')
        if sub_enabled and info["url"]:
            if not sub_on:
                h.append('<div class="warn">订阅服务现在关着，对方扫码导入前要先打开。%s</div>'
                         % form("sub_start", sel, "打开订阅服务", "ghost"))
            svg = qr_svg(info["url"])
            h.append('<div class="qr">%s</div>' % svg if svg else
                     '<div class="warn">没有 qrencode，显示不了二维码：apt install -y qrencode</div>')
            h.append('<div class="field"><label>订阅链接（Clash Verge / 小火箭 / 小飞机，带分流规则）</label>'
                     '<div class="copy"><input id="u1" readonly value="%s">'
                     '<button type="button" class="ghost" onclick="cp(\'u1\',this)">复制</button></div></div>'
                     % e(info["url"]))
            if info["b64"]:
                h.append('<div class="field"><label>备用（base64，客户端读不了上面那个时用）</label>'
                         '<div class="copy"><input id="u2" readonly value="%s">'
                         '<button type="button" class="ghost" onclick="cp(\'u2\',this)">复制</button></div></div>'
                         % e(info["b64"]))
        elif not info["links"]:
            h.append('<div class="warn">还没生成这个用户的客户端文件。到 SSH 里跑一次 bash install.sh。</div>')
        if info["links"]:
            h.append('<details><summary>分享链接（扫不了码时，逐条复制到客户端）</summary><pre>%s</pre></details>'
                     % e(info["links"]))
        h.append('<p class="hint">只发给 %s 本人。链接泄露了就点「换凭据」，旧链接马上失效。</p>' % e(sel))
        h.append('<div class="row" style="margin-top:14px">')
        h.append(form("reset", sel, "换凭据", "ghost",
                      "给 %s 换一套新凭据？旧的订阅链接马上失效，他要重新导入。" % sel))
        if not u["owner"]:
            h.append(form("del", sel, "删除", "danger", "确定删除 %s？他的节点和订阅链接马上失效。" % sel))
        h.append("</div>")
    h.append("</section>")
    h.append(ai_card(us, A))
    h.append(landing_card())
    h.append("</main>")
    h.append('<footer>只监听 127.0.0.1 · 闲置 %d 分钟自动关闭%s</footer>'
             '</body></html>' % (ARGS.idle // 60, form("quit", "", "关闭面板", "ghost mini")))
    return "".join(h)


def main_ip():
    """本机主 IP：从机主的分享链接里取（不用联网）"""
    try:
        with open(os.path.join(ARGS.dir, "clients", "links.txt"), encoding="utf-8") as f:
            for line in f:
                if line.startswith("vless://"):
                    return urllib.parse.urlsplit(line.strip()).hostname or ""
    except (OSError, ValueError):
        pass
    return ""


def ai_card(us, A):
    """每人 AI 出口卡片：最上面一人一行「用户 → 出口 → 出口 IP」"""
    hidden = '<input type="hidden" name="csrf" value="%s">' % CSRF
    ex = {x["id"]: x for x in A["exits"]}
    mip = main_ip()
    h = ['<section class="card wide"><h2>AI 出口（每人固定 IP）<span class="hint" style="font-weight:400">'
         '只有 AI 网站（ChatGPT / Claude / Gemini）走各人固定的出口，Netflix 等其它流量不变；客户端不用改</span></h2>']

    # ① 每人一行：用户 → 出口 → 出口 IP
    opts = "".join('<option value="%s">%s · %s</option>' % (e(x["id"]), e(x["name"]), e(x["ip"] or "未测"))
                   for x in A["exits"])
    h.append('<table class="aimap"><tr><th>用户</th><th>AI 出口</th><th>AI 出口 IP</th><th>状态</th>'
             '<th title="WebRTC（STUN、ChatGPT 语音）和其它 UDP 是否也走 AI 出口">WebRTC / UDP</th><th></th></tr>')
    for u in us:
        n = u["name"]
        who = '<b>%s</b>%s' % (e(n), '<span class="tag">机主</span>' if u["owner"] else "")
        a = A["assign"].get(n)
        if not a:
            ip_now = u["bind"] or mip or "本机主 IP"
            if A["exits"]:
                act = ('<form method="post" action="/action" class="row" onsubmit="return busy(this,%s)">%s'
                       '<input type="hidden" name="op" value="ai_assign"><input type="hidden" name="name" value="%s">'
                       '<select name="xid">%s</select><button class="mini">分配并锁定</button></form>'
                       % (e('"把 %s 的 AI 固定到选中的出口？分配后锁定，以后要输入他的名字才能改。"' % n), hidden, e(n), opts))
            else:
                act = '<span class="hint">先在下面「① 添加出口」</span>'
            h.append('<tr><td>%s</td><td class="hint">没分配（跟着默认出口）</td><td><span class="ipbig dim">%s</span></td>'
                     '<td><span class="st off">未锁定</span></td><td class="hint">默认出口</td><td>%s</td></tr>' % (who, e(ip_now), act))
            continue
        x = ex.get(a["exit"])
        if x and not x["hold"]:
            out, ipc, st = e(x["name"]), '<span class="ipbig">%s</span>' % e(x["ip"] or "未测"), '<span class="st on">🔒 已锁定</span>'
        elif x:
            out = e(x["name"])
            ipc = '<span class="ipbig">%s</span><div class="hint">现在测到 %s</div>' % (e(x["ip"]), e(x["seen"] or "?"))
            st = '<span class="st bad">⏸ 已暂停：IP 变了</span>'
        else:
            out, ipc, st = e(a["exit"]), "—", '<span class="st bad">⏸ 出口不存在</span>'
        chg = ('<details><summary>解锁修改…</summary>'
               '<form method="post" action="/action" onsubmit="return busy(this,null)">%s'
               '<input type="hidden" name="op" value="ai_change"><input type="hidden" name="name" value="%s">'
               '<div class="warn">改了以后 %s 的 AI IP 会变，ChatGPT / Claude 可能要重新验证。</div>'
               '<div class="row"><select name="xid">%s<option value="-">取消分配</option></select>'
               '<input name="confirm" required pattern="%s" placeholder="输入 %s 确认" style="width:140px" autocomplete="off">'
               '<button class="danger mini">确认修改</button></div></form></details>'
               % (hidden, e(n), e(n),
                  "".join('<option value="%s"%s>%s · %s</option>' % (e(y["id"]), " disabled" if y["id"] == a["exit"] else "",
                                                                   e(y["name"]), e(y["ip"] or "未测")) for y in A["exits"]),
                  e(n), e(n)))
        if a["udp"]:
            udp = ('<span class="st on">跟 AI 出口</span> ' +
                   form("ai_udp", n, "改走默认", "ghost mini",
                        "%s 的 WebRTC / UDP 改回走默认出口？网页检测 WebRTC 会显示默认出口的 IP，和 AI 网站不一致。" % n,
                        extra='<input type="hidden" name="val" value="off">'))
        else:
            udp = ('<span class="st off">走默认出口</span> ' +
                   form("ai_udp", n, "跟 AI 出口", "mini",
                        extra='<input type="hidden" name="val" value="on">'))
        h.append('<tr><td>%s</td><td>%s<span class="tag">%s</span><div class="hint">%s</div></td><td>%s</td><td>%s</td>'
                 '<td>%s</td><td>%s</td></tr>'
                 % (who, out, e(a["exit"]), "锁定于 %s" % e(a["since"]) if a["since"] else "", ipc, st, udp, chg))
    h.append('</table>')

    # ② 出口列表
    if A["exits"]:
        h.append('<h2 style="margin-top:22px">出口（%d 个）</h2>' % len(A["exits"]))
        h.append('<table><tr><th>出口</th><th>地址</th><th>锁定的 IP</th><th>状态</th><th>上次检查</th>'
                 '<th>用的人</th><th></th></tr>')
        for x in A["exits"]:
            if x["hold"]:
                st = '<span class="st bad">已暂停</span>'
            elif not x["ip"]:
                st = '<span class="st soon">还没测到 IP</span>'
            else:
                st = '<span class="st on">正常</span>'
            acts = form("ai_check", "", "测试", "ghost mini", extra='<input type="hidden" name="xid" value="%s">' % e(x["id"]))
            if not x["users"]:
                acts += " " + form("ai_del", "", "删除", "danger mini", "删除出口 %s？" % x["name"],
                                   extra='<input type="hidden" name="xid" value="%s">' % e(x["id"]))
            h.append('<tr class="%s"><td><b>%s</b><span class="tag">%s</span></td><td>%s</td><td><b>%s</b></td>'
                     '<td>%s</td><td class="hint">%s</td><td>%s</td><td class="num">%s</td></tr>'
                     % ("hold" if x["hold"] else "", e(x["name"]), e(x["id"]), e(x["label"]), e(x["ip"] or "—"), st,
                        e(x["checked"] or "—"), e("、".join(x["users"]) or "—"), acts))
            if x["hold"]:
                h.append('<tr class="hold"><td colspan="7"><div class="alarm">⚠ 出口 IP 从 <b>%s</b> 变成了 <b>%s</b>，'
                         '%s 的 AI 已暂停（直接打不开，不会改用别的 IP）。先确认这是你预期的变化（比如你自己换了 IP），'
                         '再输入出口编号 <b>%s</b> 放行：'
                         '<form method="post" action="/action" class="row" style="margin-top:8px" '
                         'onsubmit="return busy(this,%s)">%s<input type="hidden" name="op" value="ai_accept">'
                         '<input type="hidden" name="xid" value="%s">'
                         '<input name="confirm" required pattern="%s" placeholder="输入 %s" style="width:120px" autocomplete="off">'
                         '<button>确认新 IP 并恢复</button></form></div></td></tr>'
                         % (e(x["ip"]), e(x["seen"] or "?"), e("、".join(x["users"]) or "没人"), e(x["id"]),
                            e('"确认把 %s 锁定到新 IP %s？"' % (x["id"], x["seen"])), hidden,
                            e(x["id"]), e(x["id"]), e(x["id"])))
        h.append('</table><div class="row" style="margin-top:8px">%s'
                 '<span class="hint">服务器每 15 分钟自动测一次；IP 变了自动暂停用它的人，等你确认。</span></div>'
                 % form("ai_check", "", "全部测一遍", "ghost mini"))

    # ③ 添加 / 更换 / 域名
    has_local = any(x["kind"] == "local" for x in A["exits"])
    h.append('<div class="cols" style="margin-top:14px"><div>')
    if not has_local:
        h.append('<div class="box"><h3>① 添加出口</h3><div class="row">%s<span class="hint">洛杉矶现在这个 IP%s，一键加成出口 <b>la</b></span></div></div>'
                 % (form("ai_add", "", "把本机主 IP 加为出口", "mini",
                         extra='<input type="hidden" name="xid" value="la"><input type="hidden" name="aname" value="洛杉矶">'
                               '<input type="hidden" name="kind" value="local">'),
                    "（%s）" % e(mip) if mip else ""))
    h.append('<details%s><summary>%s添加别的出口（Lightsail 美国 / 本机额外 IP）</summary>'
             '<form method="post" action="/action" onsubmit="return busy(this,null)">%s'
             '<input type="hidden" name="op" value="ai_add">'
             '<div class="row field"><label style="margin:0">编号</label><input name="xid" required pattern="[a-z][a-z0-9]{0,9}" '
             'placeholder="如 us1" style="width:110px" title="小写字母开头，小写字母/数字，最长 10 位">'
             '<label style="margin:0">名称</label><input name="aname" maxlength="30" placeholder="如 Lightsail 俄勒冈" style="width:180px"></div>'
             '<div class="field"><label>出口是哪个 IP</label><select name="kind">'
             '<option value="vless">另一台 JoeVPN 机器（粘贴它的 Reality 链接）</option>'
             '<option value="bind">本机额外的 IPv4（已挂到网卡上）</option>'
             '<option value="local">本机主 IP</option></select></div>'
             '<div class="field"><label>Reality 链接 或 额外 IPv4</label>'
             '<textarea name="addr" rows="3" placeholder="vless://…  或  1.2.3.5"></textarea></div>'
             '<button>添加并测 IP</button><span class="hint"> 添加后自动经这个出口测一次 IP 并锁定。</span></form></details></div>'
             % ("" if A["exits"] else " open", "" if has_local else "① ", hidden))
    if A["exits"]:
        h.append('<details><summary>更换出口地址</summary>'
                 '<form method="post" action="/action" onsubmit="return busy(this,null)">%s'
                 '<input type="hidden" name="op" value="ai_replace">'
                 '<div class="field"><select name="xid">%s</select></div>'
                 '<div class="field"><label>新地址（Reality 链接 / 本机 IPv4 / local）</label>'
                 '<textarea name="addr" rows="3" required></textarea></div>'
                 '<div class="warn">有人在用时：先暂停他们的 AI，新地址测到的 IP 和锁定的一样才自动恢复；不一样就要你确认。</div>'
                 '<div class="row"><input name="confirm" required placeholder="再输一次出口编号" style="width:150px" autocomplete="off">'
                 '<button class="danger mini">更换</button></div></form></details>'
                 % (hidden, "".join('<option value="%s">%s（%s）</option>' % (e(x["id"]), e(x["name"]), e(x["id"]))
                                    for x in A["exits"])))
    else:
        h.append('<div class="box"><h3>怎么用</h3><p class="hint" style="margin:0">① 先添加出口（本机主 IP 一键加；'
                 'Lightsail 美国机器粘贴它的 Reality 链接）→ ② 回到上面的表，给每个人选一个出口点「分配并锁定」。'
                 '每个出口一个 IP，三个人要三个不同的 IP 就要三个出口。</p></div>')
    h.append('</div>')
    h.append('<details><summary>走 AI 出口的域名（%d 个）</summary>'
             '<div class="doms">%s</div>'
             '<form method="post" action="/action" onsubmit="return busy(this,null)">%s'
             '<input type="hidden" name="op" value="ai_domains">'
             '<textarea name="domains" rows="4">%s</textarea>'
             '<div class="row" style="margin-top:8px"><button class="ghost">保存域名</button></div></form>'
             '<div class="row" style="margin-top:6px">%s</div></details>'
             % (len(A["domains"]), "".join("<span>%s</span>" % e(d) for d in A["domains"]), hidden,
                e("\n".join(A["domains"])),
                form("ai_domains", "", "恢复默认", "ghost mini", extra='<input type="hidden" name="domains" value="default">')))
    h.append('<p class="hint">WebRTC / UDP「跟 AI 出口」：这个人除 DNS（53）和 QUIC（443）以外的 UDP 也从他的 AI 出口出去，'
             '网页检测到的 WebRTC IP 和 AI 网站一致，ChatGPT 语音也从这个 IP 出去；代价是他的海外游戏、海外语音通话 App 也会绕这个出口。'
             'YouTube / Netflix 不受影响。</p>')
    h.append('<p class="hint">锁定规则：分配后要输入名字才能改；出口连不上或 IP 变了，这个人的 AI 直接打不开，'
             '<b>不会</b>偷偷改从别的 IP 出去。Gemini 在洛杉矶 IP 用不了，要用 Gemini 的人分配到 Lightsail 美国之类的出口。</p>')
    h.append('</section>')
    return "".join(h)


def ai_tag(name, A, axs):
    a = A["assign"].get(name)
    if not a:
        return ""
    x = axs.get(a["exit"])
    if x and not x["hold"]:
        return '<span class="tag ai" title="AI 固定走 %s %s">AI 🔒%s</span>' % (e(x["name"]), e(x["ip"]), e(a["exit"]))
    return '<span class="tag aihold" title="AI 已暂停">AI ⏸%s</span>' % e(a["exit"])


def landing_card():
    L = landing()
    h = ['<section class="card wide"><h2>落地机<span class="hint" style="font-weight:400">'
         '指定域名经另一台 VPS 出去（比如香港电视台走 DMIT 香港），其它照旧从本机出去；客户端不用改</span></h2>']
    hidden = '<input type="hidden" name="csrf" value="%s">' % CSRF
    if not L:
        h.append('<form method="post" action="/action" onsubmit="return busy(this,null)">%s'
                 '<input type="hidden" name="op" value="land_set">'
                 '<div class="cols"><div>'
                 '<div class="field"><label>名称</label><input name="lname" value="DMIT 香港" maxlength="30" style="width:220px"></div>'
                 '<div class="field"><label>落地机的 Reality 链接（在落地机上运行 grep \'^vless://\' ~/JoeVPN-*/clients/links.txt | head -1，整行复制）</label>'
                 '<textarea name="link" rows="3" required placeholder="vless://…"></textarea></div>'
                 '</div><div>'
                 '<div class="field"><label>走落地的域名（含子域名，空格或换行分隔）</label>'
                 '<textarea name="domains" rows="4">%s</textarea></div>'
                 '</div></div><button>添加落地机</button>'
                 '<span class="hint"> 保存后 sing-box 会重载，所有人断一两秒。</span></form>'
                 % (hidden, e("\n".join(LAND_DEFAULT.split()))))
        h.append("</section>")
        return "".join(h)
    st = ("on", "启用") if L["on"] else ("off", "暂停")
    h.append('<div class="row"><b>%s</b><span class="tag">%s</span><span class="st %s">%s</span>'
             '<span class="grow"></span>%s%s%s</div>'
             % (e(L["LAND_NAME"]), e(L["server"]), st[0], st[1],
                form("land_test", "", "测试", "ghost") if L["on"] else "",
                form("land_off", "", "暂停", "ghost", "暂停落地机？这些域名会先照旧从本机出去。")
                if L["on"] else form("land_on", "", "启用"),
                form("land_del", "", "删除", "danger", "删除落地机设置？这些域名会照旧从本机出去。")))
    h.append('<div class="doms">%s</div>' % "".join("<span>%s</span>" % e(d) for d in L["domains"]))
    h.append('<p class="hint">走落地的流量照样算进每个人的流量统计；落地机那边也会算一份（两台机器各算各的额度）。'
             '这些域名的 QUIC 会被拒掉，浏览器和 App 会自动改用 TCP。</p>')
    h.append('<div class="cols">')
    h.append('<details><summary>改域名</summary>'
             '<form method="post" action="/action" onsubmit="return busy(this,null)">%s'
             '<input type="hidden" name="op" value="land_domains">'
             '<textarea name="domains" rows="5">%s</textarea>'
             '<div class="row" style="margin-top:8px"><button class="ghost">保存域名</button>'
             '<span class="hint">网页能打开但视频播不了，多半是视频走了别的域名，加进来</span></div></form>'
             '<div class="row" style="margin-top:6px">%s</div></details>'
             % (hidden, e("\n".join(L["domains"])),
                form("land_domains", "", "恢复默认（香港电视台）", "ghost mini",
                     extra='<input type="hidden" name="domains" value="default">')))
    h.append('<details><summary>更换落地机</summary>'
             '<form method="post" action="/action" onsubmit="return busy(this,null)">%s'
             '<input type="hidden" name="op" value="land_set">'
             '<div class="field"><label>名称</label><input name="lname" value="%s" maxlength="30" style="width:220px"></div>'
             '<div class="field"><label>新的 Reality 链接（域名清单保持不变）</label>'
             '<textarea name="link" rows="3" required placeholder="vless://…"></textarea></div>'
             '<button class="ghost">更换</button></form></details>'
             % (hidden, e(L["LAND_NAME"])))
    h.append("</div></section>")
    return "".join(h)


# ---------------- 操作 ----------------
def do_action(f):
    op = f.get("op", [""])[0]
    name = f.get("name", [""])[0].strip()
    ip = f.get("ip", [""])[0].strip()
    if op in ("sub_start", "sub_stop"):
        # 关 = 停掉并取消开机自启（重启后也不会自己开）；开 = 只开这一次，不设开机自启
        if op == "sub_start":
            rc, out = run(["systemctl", "start", "joevpn-sub"], timeout=30)
        else:
            rc, out = run(["systemctl", "disable", "--now", "joevpn-sub"], timeout=30)
        return name, (rc == 0, ("订阅服务已打开，朋友导入完记得点「关闭」" if op == "sub_start"
                                else "订阅服务已关闭，6060 不再监听，服务器重启也不会自己开") if rc == 0
                      else "操作订阅服务失败", out)
    if op.startswith("land_"):
        return "", do_land(op, f)
    if op.startswith("ai_"):
        return "", do_ai(op, f)
    if op not in ("add", "del", "reset", "on", "off", "expire") or not NAME_RE.match(name):
        return "", (False, "名字不对：小写字母开头，小写字母/数字/下划线，最长 16 位", "")
    exp = f.get("exp", [""])[0].strip()
    cmd = ["bash", "user.sh", op, name]
    if op == "add":
        if ip:
            if not IP_RE.match(ip):
                return "", (False, "出口 IP 格式不对：%s" % ip, "")
            cmd.append(ip)
        if exp:
            if not DATE_RE.match(exp):
                return "", (False, "到期日格式不对：%s" % exp, "")
            cmd.append(exp)
    if op == "expire":
        if exp in ("", "-"):
            exp = "-"
        elif not DATE_RE.match(exp):
            return name, (False, "到期日格式不对：%s" % exp, "")
        cmd.append(exp)
    rc, out = run(cmd)
    title = {"add": "已添加 %s，右边是他的二维码", "del": "已删除 %s",
             "reset": "已给 %s 换了新凭据，右边是新的二维码",
             "on": "已启用 %s，原来的订阅和节点恢复可用", "off": "已停用 %s，他现在连不上",
             "expire": ("%s 改成不限期" if exp == "-" else "已设置 %s 的到期日：" + exp)}[op] % name
    if rc != 0:
        title = "操作没成功（%s %s），看下面的输出" % (op, name)
    keep = name if (rc == 0 and op != "del") or (op == "del" and rc != 0) else ""
    return keep, (rc == 0, title, out)


DOMAIN_RE = re.compile(r"^[A-Za-z0-9*./:-]{1,253}$")


def do_land(op, f):
    if op == "land_set":
        link = f.get("link", [""])[0].strip()
        lname = f.get("lname", [""])[0].strip() or "落地机"
        if not link.startswith("vless://") or len(link) > 2000 or any(c in link for c in " \n\r\t'\""):
            return (False, "链接不对：要 vless:// 开头的一整行，不能有空格或换行", "")
        rc, out = run(["bash", "user.sh", "land", "set", link, lname])
        if rc == 0 and f.get("domains", [""])[0].strip():
            doms = re.split(r"[\s,，]+", f["domains"][0].strip())
            if any(not DOMAIN_RE.match(d) for d in doms if d):
                return (False, "落地机已保存，但域名里有不认识的字符，域名没改", out)
            rc2, out2 = run(["bash", "user.sh", "land", "domains"] + [d for d in doms if d])
            rc, out = rc2, out + "\n" + out2
        return (rc == 0, "落地机已保存并生效" if rc == 0 else "保存失败，看下面的输出", out)
    if op == "land_domains":
        raw = f.get("domains", [""])[0].strip()
        doms = ["default"] if raw == "default" else [d for d in re.split(r"[\s,，]+", raw) if d]
        if not doms or any(not DOMAIN_RE.match(d) for d in doms if d != "default"):
            return (False, "域名清单不对（空的，或有不认识的字符）", "")
        rc, out = run(["bash", "user.sh", "land", "domains"] + doms)
        return (rc == 0, "走落地的域名已更新" if rc == 0 else "没改成功，看下面的输出", out)
    sub = {"land_on": "on", "land_off": "off", "land_del": "del", "land_test": "test"}.get(op)
    if not sub:
        return (False, "未知操作", "")
    rc, out = run(["bash", "user.sh", "land", sub], timeout=180)
    title = {"on": "落地机已启用", "off": "落地机已暂停，这些域名先照旧从本机出去",
             "del": "落地机已删除", "test": "测试结果"}[sub]
    if sub == "test":
        ok = rc == 0 and "[✗]" not in out
        return (ok, "测试通过：经落地机访问正常" if ok else "测试有问题，看下面的输出", out)
    return (rc == 0, title if rc == 0 else "操作没成功，看下面的输出", out)


def do_ai(op, f):
    g = lambda k: f.get(k, [""])[0].strip()
    xid, name, confirm = g("xid"), g("name"), g("confirm")
    if xid and xid != "-" and not AI_ID_RE.match(xid):
        return (False, "出口编号不对：小写字母开头，小写字母/数字，最长 10 位", "")
    if name and not NAME_RE.match(name):
        return (False, "名字不对", "")

    def addr_of():
        a = g("addr")
        if any(c in a for c in " \n\r\t'\"") or len(a) > 2000:
            return None
        if a == "local" or a.startswith("vless://") or IP_RE.match(a):
            return a
        return None

    if op == "ai_add":
        kind = g("kind")
        addr = "local" if kind == "local" else addr_of()
        if not xid or not addr:
            return (False, "编号或地址不对：选「本机主 IP」不用填地址；Reality 链接要 vless:// 开头一整行；额外 IP 填 IPv4", "")
        if kind == "vless" and not addr.startswith("vless://"):
            return (False, "选的是「另一台 JoeVPN 机器」，要粘贴 vless:// 开头的 Reality 链接", "")
        if kind == "bind" and not IP_RE.match(addr):
            return (False, "选的是「本机额外 IPv4」，要填 IPv4 地址", "")
        cmd = ["bash", "user.sh", "ai", "add", xid, addr]
        if g("aname"):
            cmd.append(g("aname"))
        rc, out = run(cmd)
        return (rc == 0 and "[✗]" not in out, "已添加出口 %s，IP 已测并锁定" % xid if rc == 0 and "[✗]" not in out
                else "出口加上了但没测到 IP（看下面），以后测到会自动记录" if rc == 0 else "添加失败，看下面的输出", out)
    if op == "ai_assign":
        if not name or not xid:
            return (False, "缺名字或出口", "")
        rc, out = run(["bash", "user.sh", "ai", "set", name, xid])
        return (rc == 0, "%s 的 AI 已固定到 %s 并锁定" % (name, xid) if rc == 0 else "没分配成功，看下面的输出", out)
    if op == "ai_change":
        if not name or not xid:
            return (False, "缺名字或出口", "")
        if confirm != name:
            return (False, "确认的名字不对（要输入 %s），没改" % name, "")
        cmd = ["bash", "user.sh", "ai", "unset", name, "--force"] if xid == "-" else \
              ["bash", "user.sh", "ai", "set", name, xid, "--force"]
        rc, out = run(cmd)
        return (rc == 0, ("已取消 %s 的 AI 出口" % name if xid == "-" else "%s 的 AI 出口改成了 %s（已重新锁定）" % (name, xid))
                if rc == 0 else "没改成功，看下面的输出", out)
    if op == "ai_udp":
        val = g("val")
        if not name or val not in ("on", "off"):
            return (False, "参数不对", "")
        rc, out = run(["bash", "user.sh", "ai", "udp", name, val])
        return (rc == 0, ("%s 的 WebRTC / UDP 也走 AI 出口了" if val == "on" else "%s 的 WebRTC / UDP 改回走默认出口") % name
                if rc == 0 else "没改成功，看下面的输出", out)
    if op == "ai_check":
        cmd = ["bash", "user.sh", "ai", "check"] + ([xid] if xid else [])
        rc, out = run(cmd, timeout=300)
        ok = rc == 0 and "[✗]" not in out and "[!]" not in out
        return (ok, "出口 IP 都和锁定的一样" if ok else "检查有问题，看下面的输出", out)
    if op == "ai_accept":
        if not xid or confirm != xid:
            return (False, "确认的编号不对（要输入 %s），没放行" % xid, "")
        rc, out = run(["bash", "user.sh", "ai", "accept", xid], timeout=180)
        return (rc == 0, "已锁定到新 IP 并恢复" if rc == 0 else "没放行，看下面的输出", out)
    if op == "ai_del":
        rc, out = run(["bash", "user.sh", "ai", "del", xid])
        return (rc == 0, "已删除出口 %s" % xid if rc == 0 else "没删成功，看下面的输出", out)
    if op == "ai_replace":
        addr = addr_of()
        if not xid or not addr:
            return (False, "新地址不对", "")
        if confirm != xid:
            return (False, "确认的编号不对（要输入 %s），没换" % xid, "")
        rc, out = run(["bash", "user.sh", "ai", "replace", xid, addr, "--force"], timeout=300)
        return (rc == 0, "已更换出口 %s 的地址" % xid if rc == 0 else "没换成功，看下面的输出", out)
    if op == "ai_domains":
        raw = g("domains")
        doms = ["default"] if raw == "default" else [d for d in re.split(r"[\s,，]+", raw) if d]
        if not doms or any(not DOMAIN_RE.match(d) for d in doms if d != "default"):
            return (False, "域名清单不对（空的，或有不认识的字符）", "")
        rc, out = run(["bash", "user.sh", "ai", "domains"] + doms)
        return (rc == 0, "走 AI 出口的域名已更新" if rc == 0 else "没改成功，看下面的输出", out)
    return (False, "未知操作", "")


class H(BaseHTTPRequestHandler):
    server_version = "JoeVPN-panel"
    sys_version = ""

    def log_message(self, fmt, *a):
        pass

    def _host_ok(self):
        host = self.headers.get("Host", "")
        ok = {"127.0.0.1:%d" % ARGS.port, "localhost:%d" % ARGS.port}
        return host in ok

    def _send(self, code, body, ctype="text/html; charset=utf-8", loc=None):
        b = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "same-origin")   # no-referrer 会让浏览器把 Origin 发成 null
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
                         "img-src data:; form-action 'self'; frame-ancestors 'none'")
        if loc:
            self.send_header("Location", loc)
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        STATE["last"] = time.time()
        if not self._host_ok():
            return self._send(403, "forbidden", "text/plain")
        u = urllib.parse.urlsplit(self.path)
        if u.path != "/":
            return self._send(404, "not found", "text/plain")
        with LOCK:
            try:
                body = page(urllib.parse.parse_qs(u.query))
            except Exception as ex:  # 页面出错也给个能看懂的提示
                body = "<pre>面板出错：%s</pre>" % e(ex)
        self._send(200, body)

    def do_POST(self):
        STATE["last"] = time.time()
        if not self._host_ok():
            return self._send(403, "forbidden", "text/plain")
        origin = self.headers.get("Origin")
        if origin and origin not in ("http://127.0.0.1:%d" % ARGS.port, "http://localhost:%d" % ARGS.port):
            return self._send(403, "bad origin", "text/plain")
        n = min(int(self.headers.get("Content-Length", "0") or 0), 4096)
        f = urllib.parse.parse_qs(self.rfile.read(n).decode("utf-8", "replace"))
        if urllib.parse.urlsplit(self.path).path != "/action" or \
                not secrets.compare_digest(f.get("csrf", [""])[0], CSRF):
            return self._send(403, "页面过期了，刷新一下再操作", "text/plain; charset=utf-8")
        if f.get("op", [""])[0] == "quit":
            self._send(200, '<!DOCTYPE html><meta charset="utf-8"><title>JoeVPN 面板已关闭</title>'
                       '<body style="font:15px -apple-system,sans-serif;color:#1E2733;background:#EEF1F4;'
                       'display:flex;align-items:center;justify-content:center;height:90vh">'
                       '<div style="text-align:center"><h2 style="color:#0B3D8C">面板已关闭</h2>'
                       '<p>SSH 隧道也会跟着断开。可以关掉这个标签页了。</p></div>')
            threading.Thread(target=SRV.shutdown, daemon=True).start()
            return
        with LOCK:
            keep, STATE["flash"] = do_action(f)
            STATE["collected"] = 0.0
        self._send(303, "", loc="/" + ("?u=" + urllib.parse.quote(keep) if keep else ""))


def main():
    global ARGS, SRV
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True)
    ap.add_argument("--port", type=int, default=7070)
    ap.add_argument("--idle", type=int, default=1800)
    ARGS = ap.parse_args()
    srv = SRV = HTTPServer(("127.0.0.1", ARGS.port), H)

    def watchdog():
        while True:
            time.sleep(30)
            if time.time() - STATE["last"] > ARGS.idle and not LOCK.locked():
                srv.shutdown()
                return
    threading.Thread(target=watchdog, daemon=True).start()
    print("JoeVPN 面板已启动：http://127.0.0.1:%d" % ARGS.port, flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
