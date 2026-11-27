#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
ECR 微波功率源 — 机顶盒侧采集与 Web 面板
- 交接单固定架构：ESP32 -> MQTT -> Node-RED(数据处理中心) -> 本采集服务 -> Web 面板
- 订阅 Node-RED 规整后的 ecr/microwave/processed 与 processed-status
- 写入 SQLite（默认保留 7 天）
- 在 8080 端口提供纯本地 Web 面板（无 CDN 依赖，断网可用）
"""
import json
import os
import sqlite3
import threading
import time
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

try:
    import paho.mqtt.client as mqtt
except ImportError:
    raise SystemExit("缺少 python3-paho-mqtt")

DB_PATH = os.environ.get("ECR_DB", "/var/lib/ecr/ecr.db")
MQTT_HOST = os.environ.get("ECR_MQTT_HOST", "127.0.0.1")
MQTT_PORT = int(os.environ.get("ECR_MQTT_PORT", "1884"))
HTTP_PORT = int(os.environ.get("ECR_HTTP_PORT", "8080"))
RETAIN_SEC = 7 * 24 * 3600
BOOT_TEMP_C = float(os.environ.get("ECR_BOOT_TEMP_C", "35"))  # 温度≥此值视为开机
SESSION_STALE_SEC = int(os.environ.get("ECR_SESSION_STALE_SEC", "180"))  # 数据超过此时长视为掉线/断电
CHART_HOURS = 10  # 曲线图 X 轴固定 10 小时

LOCK = threading.Lock()

FIELDS = ["device_id", "device_name", "vct", "opd", "rpd", "current",
          "temperature", "alarm", "rpd_warn", "rssi", "uptime"]

NET_ALERT = "/var/lib/ecr/net_alert"


def as_bool(value):
    """固件发来的 rpd_warn 是字符串 'true'/'false'；不能直接用 bool('false')。"""
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    if isinstance(value, str):
        return value.strip().lower() in ("1", "true", "yes", "on")
    return bool(value)


def init_db():
    os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
    con = sqlite3.connect(DB_PATH)
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("""CREATE TABLE IF NOT EXISTS telemetry (
        ts INTEGER PRIMARY KEY, device_id TEXT, device_name TEXT,
        vct REAL, opd REAL, rpd REAL, current REAL, temperature INTEGER,
        alarm INTEGER, rpd_warn INTEGER, rssi INTEGER, uptime INTEGER)""")
    con.execute("""CREATE TABLE IF NOT EXISTS status (
        ts INTEGER PRIMARY KEY, device_id TEXT, state TEXT)""")
    con.commit()
    con.close()


def insert_telemetry(msg):
    # ESP32 NTP 未同步时会发 ts=0；用网关本地时间补正，否则会被 7 天清理策略删掉
    ts = int(msg.get("ts") or 0)
    if ts < 1600000000:
        ts = int(time.time())
    vals = [msg.get("device_id", ""), msg.get("device_name", ""),
            msg.get("vct", 0), msg.get("opd", 0), msg.get("rpd", 0),
            msg.get("current", 0), msg.get("temperature", 0),
            int(as_bool(msg.get("alarm", 0))), int(as_bool(msg.get("rpd_warn"))),
            msg.get("rssi", 0), msg.get("uptime", 0)]
    with LOCK:
        con = sqlite3.connect(DB_PATH)
        con.execute("INSERT OR REPLACE INTO telemetry VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                    [ts] + vals)
        con.execute("DELETE FROM telemetry WHERE ts < ?", [int(time.time()) - RETAIN_SEC])
        con.commit()
        con.close()


def insert_status(payload):
    state = payload.decode("utf-8", "ignore").strip()
    with LOCK:
        con = sqlite3.connect(DB_PATH)
        # status.ts 是主键，同一秒内可能收到多条状态；用 OR REPLACE 避免
        # IntegrityError 被 on_message 吞掉导致状态丢失。
        con.execute("INSERT OR REPLACE INTO status VALUES (?,?,?)",
                    [int(time.time()), "", state])
        con.commit()
        con.close()


def compute_sessions():
    """按温度阈值判定开机段：温度>=BOOT_TEMP_C 视为开机，跌破视为关机。
    每分钟聚合一次（该分钟内最高温度），避免 2 秒级抖动误判。
    末段兜底：若最后一条数据距今超过 SESSION_STALE_SEC（设备断电/掉线，
    等不到"跌破"信号），结束时间取最后一条数据时刻而非当前，避免时长虚增。
    返回 [{start, end, duration_min, running}]，时间精确到分钟。"""
    since = int(time.time()) - RETAIN_SEC
    with LOCK:
        con = sqlite3.connect(DB_PATH)
        rows = con.execute(
            "SELECT ts/60*60 AS m, MAX(temperature) AS t FROM telemetry "
            "WHERE ts>=? GROUP BY m ORDER BY m ASC", (since,)).fetchall()
        last_ts = con.execute("SELECT MAX(ts) FROM telemetry WHERE ts>=?", (since,)).fetchone()[0]
        con.close()
    now = int(time.time())
    fresh = last_ts is not None and (now - int(last_ts)) <= SESSION_STALE_SEC
    sessions = []
    start = None
    for minute_ts, temp in rows:
        hot = temp is not None and float(temp) >= BOOT_TEMP_C
        if hot and start is None:
            start = int(minute_ts)
        elif not hot and start is not None:
            sessions.append([start, int(minute_ts), False])
            start = None
    if start is not None:
        if fresh:
            sessions.append([start, now, True])       # 数据新鲜：仍在开机，跟随当前时间
        else:
            sessions.append([start, int(last_ts), False])  # 数据过期：冻结在最后上报时刻
    out = []
    for s, e, running in sessions:
        out.append({
            "start": datetime.fromtimestamp(s).strftime("%m-%d %H:%M"),
            "end": datetime.fromtimestamp(e).strftime("%m-%d %H:%M"),
            "duration_min": max(0, int(round((e - s) / 60.0))),
            "running": running,
        })
    return out


def on_connect(client, userdata, flags, rc):
    # 按交接单固定架构：采集服务只订阅 Node-RED 规整后的数据
    client.subscribe("ecr/microwave/processed", qos=0)
    client.subscribe("ecr/microwave/processed-status", qos=0)


def on_message(client, userdata, msg):
    try:
        if msg.topic.endswith("/processed"):
            insert_telemetry(json.loads(msg.payload.decode("utf-8")))
        elif msg.topic.endswith("/processed-status"):
            # Node-RED 规整后的状态是 JSON；兼容旧版纯字符串 online/offline
            raw = msg.payload.decode("utf-8", "ignore").strip()
            if raw.startswith("{"):
                obj = json.loads(raw)
                state = str(obj.get("state", "unknown")).strip()
            else:
                state = raw
            insert_status(state.encode("utf-8"))
    except Exception as exc:
        print("解析失败:", exc, flush=True)


HTML = r"""<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>ECR 微波功率源监测</title>
<style>
html,body{height:100%}
body{font-family:system-ui,-apple-system,"Microsoft YaHei",sans-serif;margin:0;background:#f4f6f8;color:#222;
  display:flex;flex-direction:column;overflow:hidden}
header{flex:0 0 auto;background:#12365b;color:#fff;padding:9px 18px;font-size:17px;
  display:flex;justify-content:space-between;align-items:center}
.stamp{font-size:12px;font-weight:400;opacity:.85}
.net-alert{flex:0 0 auto;background:#b71c1c;color:#fff;padding:8px 18px;font-size:13px;font-weight:600}
.wrap{flex:1 1 auto;min-height:0;display:flex;flex-direction:column;gap:7px;padding:7px 12px;overflow:hidden}
.top{flex:0 0 210px;display:grid;grid-template-columns:1.05fr 1fr;gap:9px;min-height:0}
.gauges{display:grid;grid-template-columns:1fr 1fr;grid-template-rows:1fr 1fr;gap:8px;min-height:0}
.card{background:#fff;border:1px solid #dde3e8;border-radius:8px;padding:8px 10px;min-height:0;display:flex;flex-direction:column}
.gauge .gt{color:#556;font-size:12px;flex:0 0 auto;text-align:center}
.cwrap{flex:1 1 auto;min-height:0}
canvas{width:100%;height:100%;display:block}
.status .row{display:flex;justify-content:space-between;align-items:center;font-size:12px;color:#556;flex:1}
.status .row b{font-size:14px;color:#222;font-weight:600}
.dot{display:inline-block;width:9px;height:9px;border-radius:50%;margin-right:5px;background:#999}
.ok{background:#1a9c56}.bad{background:#d8342b}
.warn{color:#c62828;font-weight:600}
.running{color:#1a9c56;font-weight:600;animation:runblink 2.5s ease-in-out infinite}
@keyframes runblink{0%,100%{opacity:1}50%{opacity:.35}}
.panel{background:#fff;border:1px solid #dde3e8;border-radius:8px;padding:8px 12px;display:flex;flex-direction:column;min-height:0}
.panel h2{font-size:13px;margin:0 0 4px;font-weight:600;flex:0 0 auto;display:flex;justify-content:space-between}
.hint{font-size:11px;color:#889;font-weight:400}
.lg{display:inline-block;width:10px;height:10px;border-radius:2px;vertical-align:-1px;margin:0 3px 0 9px}
.hint .lg:first-child{margin-left:0}
h2.stacked{display:block;text-align:center}
h2.stacked .hint{display:block;margin-top:2px}
.chart-panel{flex:1 1 0}
table{width:100%;border-collapse:collapse;font-size:11px}
th,td{text-align:left;padding:3px 7px;border-bottom:1px solid #e6eaee}
th{color:#667;font-weight:600;background:#f7f9fa}
tr.total td{font-weight:600;background:#fafbfc}
.tblwrap{flex:1 1 auto;min-height:0;overflow:auto}
footer{flex:0 0 auto;color:#889;font-size:10px;text-align:center;padding:4px}
</style></head><body>
<header><span>ECR 微波功率源 · 本地监测</span><span class="stamp">最后更新 <b id="updated">--:--:--</b></span></header>
<div id="netAlert" class="net-alert" style="display:none"></div>
<div class="wrap">
  <div class="top">
    <div class="gauges">
      <div class="card gauge"><div class="gt">控制电压 Vct</div><div class="cwrap"><canvas id="gVct" role="img" aria-label="控制电压仪表">仪表</canvas></div></div>
      <div class="card gauge"><div class="gt">正向功率 OPD</div><div class="cwrap"><canvas id="gOpd" role="img" aria-label="正向功率仪表">仪表</canvas></div></div>
      <div class="card gauge"><div class="gt">反射功率 RPD</div><div class="cwrap"><canvas id="gRpd" role="img" aria-label="反射功率仪表">仪表</canvas></div></div>
      <div class="card status">
        <div class="row"><span>状态</span><span><span id="state" class="dot"></span><b id="stateText">--</b></span></div>
        <div class="row"><span>温度</span><b><span id="temperature">--</span> ℃</b></div>
        <div class="row"><span>电流</span><b><span id="current">--</span> A</b></div>
        <div class="row"><span>告警</span><b id="alarmText">正常</b></div>
      </div>
    </div>
    <div class="panel">
      <h2 class="stacked"><span>开机时长统计</span><span class="hint">温度 ≥ 35℃ 视为开机 · 最近 7 天</span></h2>
      <div class="tblwrap"><table><thead><tr><th>开机时间</th><th>关机时间</th><th>时长（M）</th></tr></thead>
      <tbody id="sessionsBody"><tr><td colspan="3">暂无数据</td></tr></tbody></table></div>
    </div>
  </div>
  <div class="panel chart-panel">
    <h2><span>功率与温度</span><span class="hint"><i class="lg" style="background:#1a9c56"></i>正向功率 OPD<i class="lg" style="background:#d8342b"></i>反射功率 RPD<i class="lg" style="background:#e07b16"></i>温度</span></h2>
    <div class="cwrap"><canvas id="chart1" role="img" aria-label="功率与温度双纵轴曲线">曲线</canvas></div>
  </div>
  <div class="panel chart-panel">
    <h2><span>控制电压与电流</span><span class="hint"><i class="lg" style="background:#12365b"></i>控制电压 Vct<i class="lg" style="background:#7b3fa1"></i>电流</span></h2>
    <div class="cwrap"><canvas id="chart2" role="img" aria-label="控制电压与电流双纵轴曲线">曲线</canvas></div>
  </div>
</div>
<footer>数据保存在机顶盒 /var/lib/ecr/ecr.db · 设备每 2 秒上报入库 · 本页每 5 秒刷新</footer>
<script>
const $=id=>document.getElementById(id);
function fmt(v,d=2){return (v===null||v===undefined)?'--':Number(v).toFixed(d)}
function gauge(id,value,max,unit,color){
  const c=$(id),x=c.getContext('2d'),dpr=devicePixelRatio||1;
  const W=c.width=Math.max(1,c.clientWidth*dpr),H=c.height=Math.max(1,c.clientHeight*dpr);
  x.clearRect(0,0,W,H);
  const cx=W/2,cy=H*0.80,r=Math.min(W*0.34,H*0.58);
  const a0=Math.PI*0.85,a1=Math.PI*2.15;
  x.lineCap='round';x.lineWidth=Math.max(7,9*dpr);
  x.strokeStyle='#eceff2';x.beginPath();x.arc(cx,cy,r,a0,a1);x.stroke();
  const v=Math.max(0,Math.min(max,Number(value)||0));
  x.strokeStyle=color;x.beginPath();x.arc(cx,cy,r,a0,a0+(a1-a0)*(v/max));x.stroke();
  x.textAlign='center';x.fillStyle='#222';x.font='600 '+(17*dpr)+'px sans-serif';
  x.fillText(fmt(v,2),cx,cy-5*dpr);
  x.fillStyle='#778';x.font=(10*dpr)+'px sans-serif';
  x.fillText(unit+' · 余 '+fmt(max-v,2),cx,cy+12*dpr);
}
function dualChart(id,rows,cfg){
  const c=$(id),x=c.getContext('2d'),dpr=devicePixelRatio||1;
  const W=c.width=Math.max(1,c.clientWidth*dpr),H=c.height=Math.max(1,c.clientHeight*dpr);
  x.clearRect(0,0,W,H);x.fillStyle='#fff';x.fillRect(0,0,W,H);
  const L=40*dpr,R=42*dpr,T=8*dpr,B=17*dpr,pw=W-L-R,ph=H-T-B;
  if(pw<=0||ph<=0)return;
  const t1=Math.floor(Date.now()/1000),SPAN=10*3600,t0=t1-SPAN;
  x.font=(10*dpr)+'px sans-serif';
  for(let i=0;i<=4;i++){
    const y=T+ph*i/4;
    x.strokeStyle='#e8ecf0';x.lineWidth=1;x.beginPath();x.moveTo(L,y);x.lineTo(W-R,y);x.stroke();
    x.fillStyle='#889';x.textAlign='right';x.fillText((cfg.lmax*(4-i)/4).toFixed(cfg.ld||0),L-4*dpr,y+3*dpr);
    x.textAlign='left';x.fillText((cfg.rmax*(4-i)/4).toFixed(cfg.rd||0),W-R+4*dpr,y+3*dpr);
  }
  for(let i=0;i<=5;i++){
    const px=L+pw*i/5;
    x.strokeStyle='#f1f4f6';x.beginPath();x.moveTo(px,T);x.lineTo(px,T+ph);x.stroke();
    x.fillStyle='#889';x.textAlign='center';x.fillText(i===5?'现在':'-'+(10-2*i)+'h',px,H-4*dpr);
  }
  function line(key,max,color){
    if(!rows.length)return;
    x.beginPath();x.strokeStyle=color;x.lineWidth=1.8*dpr;
    let started=false;
    rows.forEach(r=>{
      const ts=Number(r.ts)||0;if(ts<t0||ts>t1+60)return;
      const px=L+pw*(ts-t0)/SPAN;
      const py=T+ph-(Math.max(0,Math.min(max,Number(r[key])||0))/max)*ph;
      if(!started){x.moveTo(px,py);started=true}else x.lineTo(px,py);
    });
    x.stroke();
  }
  cfg.lines.forEach(l=>line(l.key,l.max,l.color));
  x.textAlign='left';
}
function renderSessions(ss){
  const b=$('sessionsBody');
  if(!ss||!ss.length){b.innerHTML='<tr><td colspan="3">暂无数据</td></tr>';return}
  let total=0;
  const out=ss.slice().reverse().map(s=>{   // 最新一段排最上面
    total+=s.duration_min;
    return '<tr><td>'+s.start+'</td><td'+(s.running?' class="running"':'')+'>'+s.end+'</td><td>'+s.duration_min+'</td></tr>';
  });
  out.push('<tr class="total"><td>合计</td><td></td><td>'+total+'</td></tr>');
  b.innerHTML=out.join('');
}
async function load(){
  try{
    const j=await (await fetch('/api/latest',{cache:'no-store'})).json();
    if(j.telemetry){
      const t=j.telemetry;
      gauge('gVct',t.vct,3,'V','#12365b');
      gauge('gOpd',t.opd,200,'W','#1a9c56');
      gauge('gRpd',t.rpd,200,'W','#d8342b');
      $('temperature').textContent=fmt(t.temperature,0);
      $('current').textContent=fmt(t.current);
      $('updated').textContent=t.ts?new Date(t.ts*1000).toLocaleTimeString('zh-CN',{hour12:false}):'--:--:--';
      const a=(t.alarm>0||t.rpd_warn);
      $('alarmText').textContent=a?('报警 '+t.alarm+(t.rpd_warn?' / 反射超限':'')):'正常';
      $('alarmText').className=a?'warn':'';
    }
    const s=j.status||'unknown';
    $('state').className='dot '+(s==='online'?'ok':'bad');
    $('stateText').textContent=s==='online'?'在线':(s==='offline'?'离线':'未知');
    const na=j.net_alert||'';
    $('netAlert').style.display=na?'block':'none';
    if(na)$('netAlert').textContent=na;
    const h=await (await fetch('/api/history?hours=10',{cache:'no-store'})).json();
    dualChart('chart1',h,{lmax:200,ld:0,rmax:80,rd:0,
      lines:[{key:'opd',max:200,color:'#1a9c56'},{key:'rpd',max:200,color:'#d8342b'},{key:'temperature',max:80,color:'#e07b16'}]});
    dualChart('chart2',h,{lmax:3,ld:1,rmax:50,rd:0,
      lines:[{key:'vct',max:3,color:'#12365b'},{key:'current',max:50,color:'#7b3fa1'}]});
    const ss=await (await fetch('/api/sessions',{cache:'no-store'})).json();
    renderSessions(ss);
  }catch(e){console.error(e)}
  setTimeout(load,5000);
}
load();
</script></body></html>"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, code, body, ctype="application/json; charset=utf-8"):
        data = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        try:
            if u.path == "/":
                self._send(200, HTML, "text/html; charset=utf-8")
            elif u.path == "/api/latest":
                with LOCK:
                    con = sqlite3.connect(DB_PATH)
                    con.row_factory = sqlite3.Row
                    row = con.execute("SELECT * FROM telemetry ORDER BY ts DESC LIMIT 1").fetchone()
                    st = con.execute("SELECT state FROM status ORDER BY ts DESC LIMIT 1").fetchone()
                    con.close()
                tel = dict(row) if row else None
                if tel and "rpd_warn" in tel:
                    tel["rpd_warn"] = bool(tel["rpd_warn"])
                try:
                    with open(NET_ALERT, encoding="utf-8") as f:
                        net_alert = f.read().strip()
                except OSError:
                    net_alert = ""
                self._send(200, json.dumps({"telemetry": tel,
                                            "status": st[0] if st else "unknown",
                                            "net_alert": net_alert},
                                           ensure_ascii=False))
            elif u.path == "/api/history":
                hours = float(q.get("hours", ["0"])[0] or 0)
                with LOCK:
                    con = sqlite3.connect(DB_PATH)
                    con.row_factory = sqlite3.Row
                    if hours > 0:
                        bucket = max(1, int(hours * 3600 / 240))  # 约 240 点
                        since = int(time.time() - hours * 3600)
                        rows = con.execute(
                            "SELECT (ts/?)*? AS ts, AVG(vct) vct, AVG(opd) opd, "
                            "AVG(rpd) rpd, AVG(current) current, AVG(temperature) temperature, "
                            "MAX(alarm) alarm FROM telemetry WHERE ts>=? "
                            "GROUP BY ts/? ORDER BY ts ASC",
                            (bucket, bucket, since, bucket)).fetchall()
                    else:
                        limit = min(int(q.get("limit", ["120"])[0]), 2000)
                        rows = con.execute(
                            "SELECT ts,vct,opd,rpd,current,temperature,alarm FROM "
                            "(SELECT * FROM telemetry ORDER BY ts DESC LIMIT ?) ORDER BY ts ASC",
                            (limit,)).fetchall()
                    con.close()
                self._send(200, json.dumps([dict(r) for r in rows], ensure_ascii=False))
            elif u.path == "/api/sessions":
                self._send(200, json.dumps(compute_sessions(), ensure_ascii=False))
            elif u.path == "/api/export.csv":
                with LOCK:
                    con = sqlite3.connect(DB_PATH)
                    rows = con.execute("SELECT * FROM telemetry ORDER BY ts ASC").fetchall()
                    cols = [d[0] for d in con.description]
                    con.close()
                out = ",".join(cols) + "\n" + "\n".join(
                    ",".join(str(v) for v in r) for r in rows) + "\n"
                self._send(200, out, "text/csv; charset=utf-8")
            else:
                self._send(404, "not found", "text/plain; charset=utf-8")
        except Exception as exc:
            self._send(500, json.dumps({"error": str(exc)}))


def main():
    init_db()
    try:
        client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2)
    except AttributeError:
        client = mqtt.Client()
    client.on_connect = on_connect
    client.on_message = on_message
    client.reconnect_delay_set(min_delay=1, max_delay=10)
    while True:
        try:
            client.connect(MQTT_HOST, MQTT_PORT, 60)
            client.loop_forever()
        except Exception as exc:
            print("MQTT 连接失败，5 秒后重试:", exc, flush=True)
            time.sleep(5)


if __name__ == "__main__":
    threading.Thread(target=main, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", HTTP_PORT), Handler).serve_forever()
