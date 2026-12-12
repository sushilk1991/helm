import Foundation

/// Self-contained web reader for agent artifacts (reports, patches, briefs).
///
/// Served as-is at `/` and `/a/<id>`. It talks only to the hub's absolute JSON
/// endpoints (`GET /api/library`, `GET /api/a/<id>`, `POST /api/a/<id>`), loads no
/// external assets, and renders every server or user value through DOM nodes and
/// `textContent` — never `innerHTML` — so artifact content can't inject markup.
public enum ArtifactPage {
    public static let html: String = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="light dark">
<meta name="referrer" content="same-origin">
<title>Helm Artifacts</title>
<script>
try { var t = localStorage.getItem('helm.theme'); if (t === 'light' || t === 'dark') document.documentElement.dataset.theme = t; } catch (e) {}
</script>
<style>
:root{
  --bg:#f8f7f4;--panel:#fff;--sunk:#f1efea;--ink:#1c1d1f;--ink2:#3c3f43;--muted:#6c7076;--faint:#9b9ea4;
  --line:#e7e4de;--line2:#d8d4cc;--accent:#0e7268;--accent-ink:#0b5d55;--on-accent:#fff;
  --accent-soft:rgba(14,114,104,.07);--accent-line:rgba(14,114,104,.3);--danger:#b42318;
  --add:#1a7f37;--add-bg:rgba(26,127,55,.08);--del:#b42318;--del-bg:rgba(180,35,24,.07);
  --shadow:0 1px 2px rgba(0,0,0,.04),0 10px 28px rgba(0,0,0,.08);
  --sans:-apple-system,BlinkMacSystemFont,"SF Pro Text","Helvetica Neue",system-ui,sans-serif;
  --serif:ui-serif,"New York","Iowan Old Style",Georgia,serif;
  --mono:ui-monospace,"SF Mono",Menlo,Consolas,monospace;
  color-scheme:light;
}
:root[data-theme=dark]{
  --bg:#121314;--panel:#18191b;--sunk:#1f2123;--ink:#ebe9e5;--ink2:#c8c6c2;--muted:#989ba0;--faint:#6e7176;
  --line:#26282a;--line2:#33363a;--accent:#5fb3a8;--accent-ink:#80c9bf;--on-accent:#0c1c1a;
  --accent-soft:rgba(95,179,168,.09);--accent-line:rgba(95,179,168,.35);--danger:#f0786b;
  --add:#6cc08a;--add-bg:rgba(108,192,138,.1);--del:#f0786b;--del-bg:rgba(240,120,107,.09);
  --shadow:0 1px 2px rgba(0,0,0,.3),0 14px 36px rgba(0,0,0,.4);color-scheme:dark;
}
@media (prefers-color-scheme:dark){:root:not([data-theme=light]){
  --bg:#121314;--panel:#18191b;--sunk:#1f2123;--ink:#ebe9e5;--ink2:#c8c6c2;--muted:#989ba0;--faint:#6e7176;
  --line:#26282a;--line2:#33363a;--accent:#5fb3a8;--accent-ink:#80c9bf;--on-accent:#0c1c1a;
  --accent-soft:rgba(95,179,168,.09);--accent-line:rgba(95,179,168,.35);--danger:#f0786b;
  --add:#6cc08a;--add-bg:rgba(108,192,138,.1);--del:#f0786b;--del-bg:rgba(240,120,107,.09);
  --shadow:0 1px 2px rgba(0,0,0,.3),0 14px 36px rgba(0,0,0,.4);color-scheme:dark;
}}
*{box-sizing:border-box}
html,body{margin:0;height:100%}
body{background:var(--bg);color:var(--ink);font:15px/1.6 var(--sans);-webkit-font-smoothing:antialiased;text-rendering:optimizeLegibility}
button,input,select,textarea{font:inherit;color:inherit}
a{color:var(--accent-ink);text-decoration-color:var(--accent-line);text-underline-offset:2px}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:4px}
.sr{position:absolute;width:1px;height:1px;overflow:hidden;clip:rect(0 0 0 0);white-space:nowrap}
svg{width:16px;height:16px;flex:none;stroke:currentColor;fill:none;stroke-width:1.6;stroke-linecap:round;stroke-linejoin:round}

.app{display:grid;grid-template-columns:256px minmax(0,1fr) 380px;grid-template-rows:52px minmax(0,1fr);height:100vh;height:100dvh}
.app[data-view=home]{grid-template-columns:256px minmax(0,1fr)}
.app[data-view=home] .thread,.app[data-view=home] #ver-btn,.app[data-view=home] #copy-btn{display:none}

.top{grid-column:1/-1;display:flex;align-items:center;gap:10px;padding:0 12px 0 16px;border-bottom:1px solid var(--line);background:var(--bg);min-width:0}
.brand{display:flex;align-items:center;gap:8px;font-weight:600;font-size:14px;color:var(--ink);text-decoration:none;letter-spacing:-.01em}
.brand i{width:10px;height:10px;border-radius:3px;background:var(--accent);display:block}
.crumb{flex:1;min-width:0;display:flex;align-items:center;gap:8px;color:var(--muted);font-size:13px}
.crumb span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis;color:var(--ink2)}
.tools{display:flex;align-items:center;gap:6px;position:relative}
.btn{display:inline-flex;align-items:center;gap:6px;height:30px;padding:0 11px;border-radius:7px;border:1px solid var(--line2);background:var(--panel);font-size:13px;font-weight:500;cursor:pointer;white-space:nowrap}
.btn:hover{border-color:var(--faint)}
.btn.primary{background:var(--accent);border-color:var(--accent);color:var(--on-accent)}
.btn.primary:hover{filter:brightness(1.06)}
.btn[disabled]{opacity:.55;cursor:default}
.btn.ghost{border-color:transparent;background:transparent;color:var(--muted)}
.btn.ghost:hover{color:var(--ink);background:var(--sunk)}
.icon{width:30px;padding:0;justify-content:center}
.pill{font-variant-numeric:tabular-nums}
.pill b{font-weight:600;color:var(--accent-ink)}
#lib-btn{display:none}

dialog{background:var(--panel);color:var(--ink);border:1px solid var(--line2);border-radius:16px;width:min(720px,94vw);max-height:88dvh;padding:24px}
dialog::backdrop{background:rgba(0,0,0,.48)}
dialog .btn{position:sticky;top:0;float:right}
.pop{max-height:70dvh;overflow:auto;position:absolute;top:38px;right:0;width:280px;background:var(--panel);border:1px solid var(--line);border-radius:10px;box-shadow:var(--shadow);padding:6px;z-index:40}
.pop[hidden]{display:none}
.pop h3{margin:6px 8px 2px;font-size:12px;font-weight:600;color:var(--ink2)}
.pop p{margin:0 8px 6px;font-size:12px;color:var(--muted);line-height:1.45}
.pop button{display:flex;width:100%;justify-content:space-between;align-items:center;gap:8px;border:0;background:none;padding:7px 8px;border-radius:6px;font-size:13px;cursor:pointer;text-align:left}
.pop button:hover,.pop button[aria-checked=true]{background:var(--sunk)}
.pop button small{color:var(--muted);font-size:12px}

.lib{grid-row:2;border-right:1px solid var(--line);overflow:auto;padding:14px 10px 24px;background:var(--bg)}
.lib-head{display:flex;align-items:baseline;justify-content:space-between;padding:0 8px 8px}
.lib-head a{font-size:12px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;color:var(--muted);text-decoration:none}
.lib-head span{font-size:12px;color:var(--faint)}
.lib input{width:100%;height:30px;border:1px solid var(--line);border-radius:7px;background:var(--panel);padding:0 10px;font-size:13px;margin-bottom:8px}
.lib ul{list-style:none;margin:0;padding:0}
.lib-item{display:block;padding:8px 10px;border-radius:7px;text-decoration:none;color:var(--ink)}
.lib-item:hover{background:var(--sunk)}
.lib-item[aria-current=page]{background:var(--accent-soft);box-shadow:inset 2px 0 0 var(--accent)}
.lib-item .t{display:block;font-size:13.5px;font-weight:500;line-height:1.35;overflow:hidden;text-overflow:ellipsis;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical}
.lib-item .s{display:block;font-size:12px;color:var(--muted);margin-top:2px}
.lib-empty{font-size:13px;color:var(--muted);padding:8px 10px}

main{grid-row:2;overflow:auto;scroll-behavior:smooth;min-width:0}
.read{max-width:704px;margin:0 auto;padding:52px 36px 140px}
.eyebrow{margin:0 0 10px;font-size:11.5px;font-weight:600;letter-spacing:.08em;text-transform:uppercase;color:var(--accent-ink)}
h1.title{margin:0;font:600 34px/1.18 var(--serif);letter-spacing:-.015em;text-wrap:balance}
.subtitle{margin:12px 0 0;font-size:17px;line-height:1.5;color:var(--ink2);text-wrap:pretty}
.meta{display:flex;flex-wrap:wrap;align-items:center;gap:6px 10px;margin:18px 0 0;padding-bottom:22px;border-bottom:1px solid var(--line);font-size:13px;color:var(--muted)}
.meta .sep{color:var(--faint)}
.linkish{border:0;background:none;padding:0;color:var(--accent-ink);cursor:pointer;font-size:13px;font-weight:500}
.toc{margin:22px 0 4px;padding:14px 18px;border:1px solid var(--line);border-radius:10px;background:var(--panel)}
.toc p{margin:0 0 6px;font-size:12px;font-weight:600;color:var(--muted);letter-spacing:.04em;text-transform:uppercase}
.toc ol{margin:0;padding-left:20px;font-size:14px;color:var(--muted)}
.toc li{padding:2px 0}
.toc a{color:var(--ink2);text-decoration:none}
.toc a:hover{color:var(--accent-ink);text-decoration:underline}

.sec{position:relative;padding-top:34px;scroll-margin-top:12px}
.sec::before{content:"";position:absolute;left:-18px;top:38px;bottom:0;width:2px;border-radius:2px;background:transparent;transition:background .2s}
.sec.is-active::before{background:var(--accent)}
.sec-head{display:flex;flex-wrap:wrap;align-items:baseline;gap:12px;justify-content:space-between}
.sec h2{margin:0;font:600 22px/1.3 var(--serif);letter-spacing:-.01em;text-wrap:balance}
.sec-actions{display:flex;gap:2px;align-items:center;flex:none;opacity:0;transition:opacity .15s}
.sec:hover .sec-actions,.sec:focus-within .sec-actions,.sec.is-active .sec-actions{opacity:1}
@media (hover:none){.sec-actions{opacity:1}}
.sec-actions .btn{height:28px;padding:0 8px;font-size:12.5px}
.notes{border:1px solid var(--line);background:var(--panel);color:var(--muted);border-radius:999px;height:24px;padding:0 9px;font-size:12px;cursor:pointer;flex:none}
.notes:hover{color:var(--accent-ink);border-color:var(--accent-line)}
.notes.wait{color:var(--accent-ink);border-color:var(--accent-line)}

.md{font-size:16px;line-height:1.7;color:var(--ink)}
.md p{margin:12px 0}
.md h3,.md h4,.md h5,.md h6{margin:22px 0 6px;font-size:15px;font-weight:600;letter-spacing:-.005em}
.md ul,.md ol{margin:10px 0;padding-left:22px}
.md li{margin:4px 0}
.md li::marker{color:var(--faint)}
.md blockquote{margin:14px 0;padding:2px 0 2px 14px;border-left:2px solid var(--line2);color:var(--ink2)}
.md code{font:.86em/1.4 var(--mono);background:var(--sunk);padding:.12em .36em;border-radius:4px}
.md strong{font-weight:600}
.code{position:relative;margin:16px 0;border:1px solid var(--line);border-radius:9px;background:var(--sunk);overflow:hidden}
.code pre{margin:0;padding:14px 16px;overflow:auto;font:12.5px/1.6 var(--mono);tab-size:4}
.code pre code{background:none;padding:0;font:inherit}
.code .lang{position:absolute;left:12px;top:7px;font:11px var(--mono);color:var(--faint)}
.code .lang+.copy+pre{padding-top:30px}
.code .copy{position:absolute;right:6px;top:6px;height:24px;padding:0 8px;font-size:11.5px;opacity:0;transition:opacity .15s}
.code:hover .copy,.code .copy:focus-visible{opacity:1}
@media (hover:none){.code .copy{opacity:1}}
.ln{display:block;margin:0 -16px;padding:0 16px;white-space:pre}
.ln.add{background:var(--add-bg);color:var(--add)}
.ln.del{background:var(--del-bg);color:var(--del)}
.ln.hunk{color:var(--accent-ink)}

.home h1{margin:0;font:600 30px/1.2 var(--serif);letter-spacing:-.015em}
.home .subtitle{font-size:15.5px;color:var(--muted)}
.rows{list-style:none;margin:26px 0 0;padding:0;border-top:1px solid var(--line)}
.rows a{display:grid;grid-template-columns:72px minmax(0,1fr) auto;gap:14px;align-items:baseline;padding:14px 4px;border-bottom:1px solid var(--line);text-decoration:none;color:var(--ink)}
.rows a:hover .rt{color:var(--accent-ink)}
.rows .rk{font-size:11px;font-weight:600;letter-spacing:.07em;text-transform:uppercase;color:var(--muted)}
.rows .rt{font-size:15.5px;font-weight:500;line-height:1.4}
.rows .rd{font-size:12.5px;color:var(--muted);white-space:nowrap}
.state{color:var(--muted)}
.state h1{color:var(--ink);font:600 24px/1.3 var(--serif);margin:0 0 8px}
.state .btn{margin-top:14px}
.sk{height:14px;border-radius:6px;background:var(--sunk);margin:12px 0}
.sk.h{height:32px;width:70%;margin-bottom:22px}

.thread{grid-row:2;border-left:1px solid var(--line);background:var(--panel);display:flex;flex-direction:column;min-height:0}
.th-head{display:flex;align-items:center;gap:8px;padding:14px 16px 10px;border-bottom:1px solid var(--line)}
.th-head h2{margin:0;font-size:13px;font-weight:600}
.th-head .count{font-size:12px;color:var(--muted)}
.th-head .chip{margin-left:auto;display:inline-flex;align-items:center;gap:4px;font-size:12px;border:1px solid var(--line2);border-radius:999px;padding:1px 4px 1px 9px;background:var(--sunk)}
.th-head .chip button{border:0;background:none;cursor:pointer;color:var(--muted);padding:0 4px;font-size:14px;line-height:1}
#drawer-handle{display:none}
.th-list{flex:1;overflow:auto;padding:4px 16px 16px;overscroll-behavior:contain}
.grp{padding-top:14px}
.grp-h{display:block;width:100%;text-align:left;border:0;background:none;padding:4px 0;font-size:12px;font-weight:600;color:var(--muted);cursor:pointer;letter-spacing:.01em;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.grp-h:hover{color:var(--accent-ink)}
.grp.is-active .grp-h{color:var(--accent-ink)}
.item{padding:10px 0;border-bottom:1px solid var(--line)}
.grp .item:last-child{border-bottom:0}
.msg-meta{display:flex;align-items:center;gap:8px;font-size:11.5px;color:var(--muted);margin-bottom:3px}
.badge{font-weight:600;letter-spacing:.02em;color:var(--ink2)}
.k-question .badge{color:var(--accent-ink)}
.ver{border:1px solid var(--line2);border-radius:4px;padding:0 4px;font-size:10.5px}
.saved{display:inline-flex;align-items:center;gap:3px;color:var(--accent-ink)}
.saved svg{width:12px;height:12px;stroke-width:2}
.msg-meta time,.note-link{margin-left:auto;white-space:nowrap}
.note-link{color:inherit;text-decoration:none}
.note-link:hover{text-decoration:underline}
.plain{margin:0;font-size:14px;line-height:1.55;white-space:pre-wrap;overflow-wrap:anywhere}
.answer{margin-top:8px;padding:10px 12px;border-radius:8px;background:var(--accent-soft);border-left:2px solid var(--accent)}
.answer .md{font-size:14px;line-height:1.6}
.answer .md p:first-child{margin-top:0}.answer .md p:last-child{margin-bottom:0}
.answer .code pre{font-size:12px}
.pending{margin-top:8px;display:flex;align-items:center;gap:8px;font-size:12.5px;color:var(--muted)}
.dots{display:inline-flex;gap:3px}
.dots i{width:4px;height:4px;border-radius:50%;background:var(--accent);animation:blink 1.2s infinite both}
.dots i:nth-child(2){animation-delay:.2s}.dots i:nth-child(3){animation-delay:.4s}
@keyframes blink{0%,80%,100%{opacity:.25}40%{opacity:1}}
.th-empty{padding:22px 4px;font-size:13.5px;color:var(--muted);line-height:1.55}
.th-empty strong{display:block;color:var(--ink2);font-weight:600;margin-bottom:4px}

.composer{border-top:1px solid var(--line);padding:12px 16px calc(12px + env(safe-area-inset-bottom));background:var(--panel)}
.c-row{display:flex;align-items:center;gap:8px;margin-bottom:8px;flex-wrap:wrap}
.seg{display:inline-flex;background:var(--sunk);border-radius:8px;padding:2px}
.seg input{position:absolute;opacity:0;pointer-events:none}
.seg span{display:block;padding:3px 10px;border-radius:6px;font-size:12.5px;font-weight:500;color:var(--muted);cursor:pointer}
.seg input:checked+span{background:var(--panel);color:var(--ink);box-shadow:0 1px 2px rgba(0,0,0,.12)}
.seg input:focus-visible+span{outline:2px solid var(--accent);outline-offset:1px}
.on{display:flex;align-items:center;gap:6px;font-size:12.5px;color:var(--muted);min-width:0;flex:1}
.on select{flex:1;min-width:0;height:28px;border:1px solid var(--line);border-radius:7px;background:var(--panel);padding:0 6px;font-size:12.5px}
.composer textarea{display:block;width:100%;min-height:78px;max-height:40vh;resize:vertical;border:1px solid var(--line2);border-radius:9px;background:var(--bg);padding:10px 12px;font-size:14px;line-height:1.5}
.composer textarea:focus{outline:none;border-color:var(--accent);box-shadow:0 0 0 3px var(--accent-soft)}
.c-foot{display:flex;align-items:flex-start;justify-content:space-between;gap:12px;margin-top:8px}
.hint{margin:0;font-size:12px;line-height:1.45;color:var(--muted)}
.status{margin:6px 0 0;font-size:12.5px;min-height:0}
.status:empty{display:none}
.status.ok{color:var(--accent-ink)}
.status.err{color:var(--danger)}

.toast{position:fixed;left:50%;bottom:24px;transform:translate(-50%,8px);opacity:0;pointer-events:none;background:var(--ink);color:var(--bg);font-size:13px;font-weight:500;padding:8px 14px;border-radius:8px;box-shadow:var(--shadow);transition:opacity .18s,transform .18s;z-index:60}
.toast.show{opacity:1;transform:translate(-50%,0)}
.scrim{position:fixed;inset:0;background:rgba(0,0,0,.28);z-index:20;opacity:0;pointer-events:none;transition:opacity .2s}
.scrim.show{opacity:1;pointer-events:auto}

@media (max-width:1100px){
  .app,.app[data-view=home]{grid-template-columns:minmax(0,1fr) 360px}
  .app[data-view=home]{grid-template-columns:minmax(0,1fr)}
  #lib-btn{display:inline-flex}
  .lib{position:fixed;top:52px;bottom:0;left:0;width:290px;z-index:30;transform:translateX(-100%);transition:transform .22s ease;box-shadow:var(--shadow);background:var(--bg)}
  .app.nav-open .lib{transform:none}
  main{grid-column:1}
  .thread{grid-column:2}
}
@media (max-width:760px){
  .app,.app[data-view=home]{grid-template-columns:minmax(0,1fr)}
  .top{padding:0 8px 0 12px;gap:6px}
  .brand span,.crumb{display:none}
  .tools{margin-left:auto}
  #copy-btn .lbl{display:none}
  .read{padding:30px 20px 120px}
  h1.title{font-size:28px}
  .sec::before{left:-12px}
  .sec-head{display:block}
  .sec-actions{margin-top:5px;opacity:1;flex-wrap:wrap}
  .sec-actions .btn{height:36px}
  .sec-head h2{font-size:21px;line-height:1.3}
  .rows a{grid-template-columns:minmax(0,1fr) auto;gap:4px 12px}
  .rows .rk{grid-column:1/-1}
  .thread{position:fixed;left:0;right:0;bottom:0;height:min(84dvh,720px);z-index:30;border:1px solid var(--line);border-bottom:0;border-radius:14px 14px 0 0;box-shadow:var(--shadow);transform:translateY(calc(100% - 52px - env(safe-area-inset-bottom)));transition:transform .26s cubic-bezier(.2,.8,.2,1)}
  .thread.open{transform:none}
  #drawer-handle{display:flex;align-items:center;gap:8px;width:100%;height:52px;flex:none;padding:0 16px calc(env(safe-area-inset-bottom));border:0;background:none;cursor:pointer;font-size:14px;font-weight:600;position:relative}
  #drawer-handle::before{content:"";position:absolute;top:6px;left:50%;width:36px;height:4px;margin-left:-18px;border-radius:2px;background:var(--line2)}
  #drawer-handle .count{font-weight:400;color:var(--muted);font-size:13px}
  #drawer-handle .wait{margin-left:auto;font-weight:500;font-size:12.5px;color:var(--accent-ink)}
  #drawer-handle svg{margin-left:auto;transition:transform .2s}
  #drawer-handle .wait+svg{margin-left:6px}
  .thread.open #drawer-handle svg{transform:rotate(180deg)}
  .th-head h2,.th-head .count{display:none}
  .th-head{padding:0 16px;border-bottom:0}
  .th-head:has(.chip){padding:0 16px 8px}
  .th-head .chip{margin-left:0}
  .thread:not(.open) .th-head,.thread:not(.open) .th-list,.thread:not(.open) .composer{visibility:hidden}
  .composer textarea{font-size:16px}
}
@media (prefers-reduced-motion:reduce){*,*::before{transition:none!important;animation:none!important;scroll-behavior:auto!important}}
</style>
</head>
<body>
<div class="app" id="app" data-view="home">
  <header class="top">
    <button class="btn ghost icon" id="lib-btn" type="button" aria-label="Show library" aria-controls="lib" aria-expanded="false"><svg viewBox="0 0 16 16"><rect x="2" y="2.5" width="12" height="11" rx="2"/><path d="M6 2.5v11"/></svg></button>
    <a class="brand" href="/" id="brand"><i aria-hidden="true"></i><span>Helm</span></a>
    <div class="crumb" aria-hidden="true"><span>/</span><span id="crumb">Artifacts</span></div>
    <div class="tools">
      <button class="btn ghost pill" id="ver-btn" type="button" aria-haspopup="true" aria-expanded="false" aria-controls="ver-pop">Version <b id="ver-num"></b></button>
      <div class="pop" id="ver-pop" role="menu" aria-label="Version history" hidden></div>
      <button class="btn" id="copy-btn" type="button"><svg viewBox="0 0 16 16"><path d="M6.5 9.5a3 3 0 0 0 4.2 0l2-2a3 3 0 0 0-4.2-4.2l-.7.7"/><path d="M9.5 6.5a3 3 0 0 0-4.2 0l-2 2a3 3 0 0 0 4.2 4.2l.7-.7"/></svg><span class="lbl">Copy link</span></button>
      <button class="btn ghost icon" id="theme-btn" type="button" aria-label="Theme: system"><svg viewBox="0 0 16 16"><circle cx="8" cy="8" r="5.5"/><path d="M8 2.5v11" /><path d="M8 2.5a5.5 5.5 0 0 1 0 11z" fill="currentColor"/></svg></button>
    </div>
  </header>

  <nav class="lib" id="lib" aria-label="Artifact library">
    <div class="lib-head"><a href="/" id="lib-home">Artifacts</a><span id="lib-count"></span></div>
    <input id="lib-filter" type="search" placeholder="Filter" aria-label="Filter artifacts" autocomplete="off">
    <ul id="lib-list"></ul>
  </nav>

  <main id="main" tabindex="-1"></main>

  <aside class="thread" id="thread" aria-label="Discussion">
    <button id="drawer-handle" type="button" aria-expanded="false" aria-controls="thread-list composer">Discussion <span class="count" id="handle-count"></span><span class="wait" id="handle-wait" hidden>Working…</span><svg viewBox="0 0 16 16"><path d="M4 10l4-4 4 4"/></svg></button>
    <div class="th-head" id="thread-body-head"><h2>Discussion</h2><span class="count" id="thread-count"></span><span id="filter-chip"></span></div>
    <div class="th-list" id="thread-list"></div>
    <form class="composer" id="composer" novalidate>
      <div class="c-row">
        <div class="seg" role="radiogroup" aria-label="Note type">
          <label><input type="radio" name="kind" value="feedback" checked><span>Feedback</span></label>
          <label><input type="radio" name="kind" value="question"><span>Ask a question</span></label>
        </div>
        <label class="on">on <select id="c-section" aria-label="Section"></select></label>
      </div>
      <textarea id="c-text" rows="3" maxlength="4000" aria-label="Your note" aria-describedby="c-hint"></textarea>
      <div class="c-foot">
        <p class="hint" id="c-hint"></p>
        <button class="btn primary" id="c-send" type="submit">Send feedback</button>
      </div>
      <p class="status" id="c-status" role="status" aria-live="polite"></p>
    </form>
  </aside>
</div>
<div class="scrim" id="scrim"></div>
<div class="toast" id="toast" role="status" aria-live="polite"></div>
<div class="sr" id="live" aria-live="polite"></div>

<script>
(() => {
'use strict';
const $ = (id) => document.getElementById(id);
const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)');
const narrow = matchMedia('(max-width: 760px)');
const KINDS = { report: 'Report', patch: 'Patch', brief: 'Brief' };
const MSG = { feedback: 'Feedback', question: 'Question', answer: 'Answer' };
const HINT = {
  feedback: 'Helm replies here using this document. No work starts.',
  question: 'Helm answers from this document in the thread.'
};
const S = { lib: null, art: null, id: null, filter: null, active: null, timer: 0, pollStart: 0, seq: 0, sending: false, sigArticle: '' };

function el(tag, attrs, ...kids) {
  const n = document.createElement(tag);
  if (attrs) for (const k in attrs) {
    const v = attrs[k];
    if (v == null || v === false) continue;
    if (k === 'class') n.className = v;
    else if (k.slice(0, 2) === 'on') n.addEventListener(k.slice(2), v);
    else n.setAttribute(k, v === true ? '' : String(v));
  }
  for (const c of kids.flat()) if (c != null && c !== false) n.append(c instanceof Node ? c : String(c));
  return n;
}
function svg(path) {
  const ns = 'http://www.w3.org/2000/svg';
  const s = document.createElementNS(ns, 'svg'); s.setAttribute('viewBox', '0 0 16 16'); s.setAttribute('aria-hidden', 'true');
  const p = document.createElementNS(ns, 'path'); p.setAttribute('d', path); s.append(p); return s;
}
const str = (v) => (v == null ? '' : String(v));
const kindLabel = (k) => KINDS[k] || (str(k) ? str(k)[0].toUpperCase() + str(k).slice(1) : 'Artifact');
const anchor = (sid) => 's-' + str(sid);
const vEq = (a, b) => str(a) === str(b);

/* ---------- time ---------- */
function rel(iso) {
  const d = new Date(iso); const t = d.getTime();
  if (!iso || isNaN(t)) return str(iso);
  const s = (Date.now() - t) / 1000;
  if (s < 45) return 'just now';
  if (s < 3600) return Math.round(s / 60) + 'm ago';
  if (s < 86400) return Math.round(s / 3600) + 'h ago';
  if (s < 172800) return 'yesterday';
  if (s < 604800) return Math.round(s / 86400) + 'd ago';
  return d.toLocaleDateString(undefined, { month: 'short', day: 'numeric', year: d.getFullYear() === new Date().getFullYear() ? undefined : 'numeric' });
}
function timeEl(iso, prefix) {
  const d = new Date(iso);
  return el('time', { datetime: str(iso), title: isNaN(d) ? null : d.toLocaleString(), 'data-ts': str(iso), 'data-pre': prefix || '' }, (prefix || '') + rel(iso));
}
setInterval(() => document.querySelectorAll('time[data-ts]').forEach((t) => { t.textContent = t.dataset.pre + rel(t.dataset.ts); }), 60000);

/* ---------- light markdown, DOM only ---------- */
const INL = /(`[^`\n]+`)|(\*\*[^*\n]+\*\*)|(\[([^\]\n]+)\]\((https?:\/\/[^\s)]+)\))|(\*[^*\s][^*\n]*\*)/g;
function inline(t) {
  const f = document.createDocumentFragment(); let last = 0, m;
  INL.lastIndex = 0;
  while ((m = INL.exec(t))) {
    if (m.index > last) f.append(t.slice(last, m.index));
    if (m[1]) f.append(el('code', null, m[1].slice(1, -1)));
    else if (m[2]) f.append(el('strong', null, m[2].slice(2, -2)));
    else if (m[3]) f.append(el('a', { href: m[5], target: '_blank', rel: 'noopener noreferrer' }, m[4]));
    else f.append(el('em', null, m[6].slice(1, -1)));
    last = INL.lastIndex;
  }
  if (last < t.length) f.append(t.slice(last));
  return f;
}
function lines(buf) { const f = document.createDocumentFragment(); buf.forEach((l, i) => { if (i) f.append(el('br')); f.append(inline(l)); }); return f; }
const BLOCK = /^(```|#{1,4}\s|\s*[-*+]\s|\s*\d+[.)]\s|>)/;
function md(src, diffHint) {
  const f = document.createDocumentFragment();
  const L = str(src).replace(/\r\n?/g, '\n').split('\n');
  let i = 0;
  while (i < L.length) {
    const line = L[i];
    if (/^```/.test(line)) {
      const lang = line.slice(3).trim(); const buf = []; i++;
      while (i < L.length && !/^```/.test(L[i])) buf.push(L[i++]);
      i++; f.append(codeBlock(buf.join('\n'), lang, diffHint)); continue;
    }
    if (!line.trim()) { i++; continue; }
    const h = line.match(/^(#{1,4})\s+(.*)$/);
    if (h) { f.append(el('h' + (h[1].length + 2), null, inline(h[2]))); i++; continue; }
    const listKind = /^\s*[-*+]\s+/.test(line) ? 'ul' : /^\s*\d+[.)]\s+/.test(line) ? 'ol' : null;
    if (listKind) {
      const re = listKind === 'ul' ? /^\s*[-*+]\s+/ : /^\s*\d+[.)]\s+/; const list = el(listKind);
      while (i < L.length && re.test(L[i])) list.append(el('li', null, inline(L[i++].replace(re, ''))));
      f.append(list); continue;
    }
    if (/^>/.test(line)) {
      const buf = []; while (i < L.length && /^>/.test(L[i])) buf.push(L[i++].replace(/^>\s?/, ''));
      f.append(el('blockquote', null, el('p', null, lines(buf)))); continue;
    }
    const buf = [line]; i++;
    while (i < L.length && L[i].trim() && !BLOCK.test(L[i])) buf.push(L[i++]);
    f.append(el('p', null, lines(buf)));
  }
  return f;
}
function codeBlock(text, lang, diffHint) {
  const code = el('code');
  const isDiff = lang === 'diff' || (diffHint && /^(\+|-|@@)/m.test(text));
  if (isDiff) {
    for (const ln of text.split('\n')) {
      const c = /^@@/.test(ln) ? 'hunk' : /^\+(?!\+\+ )/.test(ln) ? 'add' : /^-(?!-- )/.test(ln) ? 'del' : '';
      code.append(el('span', { class: 'ln ' + c }, ln || ' '));
    }
  } else code.textContent = text;
  return el('div', { class: 'code' },
    lang ? el('span', { class: 'lang' }, lang) : null,
    el('button', { class: 'btn copy', type: 'button', 'aria-label': 'Copy code', onclick: () => copyText(text, 'Code copied') }, 'Copy'),
    el('pre', { tabindex: '0' }, code));
}

/* ---------- network ---------- */
async function api(path, opts) {
  const r = await fetch(path, Object.assign({ headers: { Accept: 'application/json' }, cache: 'no-store', credentials: 'same-origin' }, opts));
  let body = null; try { body = await r.json(); } catch (e) {}
  if (!r.ok || (body && typeof body === 'object' && !Array.isArray(body) && body.error)) {
    throw new Error(str(body && body.error) || (r.status === 404 ? 'Not found.' : 'Request failed (' + r.status + ').'));
  }
  return body;
}
const artPath = (id) => '/api/a/' + encodeURIComponent(id);

/* ---------- ui helpers ---------- */
let toastTimer = 0;
function toast(msg) { const t = $('toast'); t.textContent = msg; t.classList.add('show'); clearTimeout(toastTimer); toastTimer = setTimeout(() => t.classList.remove('show'), 1800); }
function announce(msg) { $('live').textContent = ''; setTimeout(() => { $('live').textContent = msg; }, 30); }
async function copyText(text, done) {
  try { await navigator.clipboard.writeText(text); }
  catch (e) {
    // Clipboard API needs a secure context; tailnet http falls back to execCommand.
    const ta = el('textarea', { style: 'position:fixed;opacity:0', readonly: true }); ta.value = text;
    document.body.append(ta); ta.select();
    let ok = false; try { ok = document.execCommand('copy'); } catch (e2) {}
    ta.remove(); if (!ok) { window.prompt('Copy this link', text); return; }
  }
  toast(done || 'Copied');
}
function syncScrim() { $('scrim').classList.toggle('show', $('app').classList.contains('nav-open') || (narrow.matches && $('thread').classList.contains('open'))); }
function setNav(open) { $('app').classList.toggle('nav-open', open); $('lib-btn').setAttribute('aria-expanded', String(open)); syncScrim(); }
function setDrawer(open) { $('thread').classList.toggle('open', open); $('drawer-handle').setAttribute('aria-expanded', String(open)); syncScrim(); }
function scrollToEl(n) { if (n) n.scrollIntoView({ behavior: reduceMotion.matches ? 'auto' : 'smooth', block: 'start' }); }

/* ---------- theme ---------- */
const THEMES = ['system', 'light', 'dark'];
function applyTheme(t) {
  if (t === 'system') delete document.documentElement.dataset.theme; else document.documentElement.dataset.theme = t;
  $('theme-btn').setAttribute('aria-label', 'Theme: ' + t); $('theme-btn').title = 'Theme: ' + t;
}
let theme = document.documentElement.dataset.theme || 'system';
applyTheme(theme);
$('theme-btn').addEventListener('click', () => {
  theme = THEMES[(THEMES.indexOf(theme) + 1) % 3]; applyTheme(theme);
  try { if (theme === 'system') localStorage.removeItem('helm.theme'); else localStorage.setItem('helm.theme', theme); } catch (e) {}
});

/* ---------- drafts ---------- */
const draftKey = (id) => 'helm.artifact.draft.' + id;
const memDrafts = {};
function readDraft(id) { try { const v = localStorage.getItem(draftKey(id)); if (v) return JSON.parse(v); } catch (e) {} return memDrafts[id] || null; }
function writeDraft() {
  if (!S.id) return;
  const d = { kind: currentKind(), section: $('c-section').value, text: $('c-text').value };
  memDrafts[S.id] = d;
  try { if (d.text) localStorage.setItem(draftKey(S.id), JSON.stringify(d)); else localStorage.removeItem(draftKey(S.id)); } catch (e) {}
}
const currentKind = () => (document.querySelector('input[name=kind]:checked') || {}).value || 'feedback';
function setKind(k) {
  const r = document.querySelector('input[name=kind][value="' + (k === 'question' ? 'question' : 'feedback') + '"]'); if (r) r.checked = true;
  syncComposerCopy();
}
function syncComposerCopy() {
  const q = currentKind() === 'question';
  const monitor = !q && S.art && S.art.monitorTitle;
  $('c-hint').textContent = q ? HINT.question : monitor ? 'Read-only · ' + monitor
    : S.art?.goalFeedback ? 'Helm replies here. The goal reads feedback on its next run.' : HINT.feedback;
  $('c-text').placeholder = q ? 'Ask about this section…' : 'What should change, or what landed well?';
  if (!S.sending) $('c-send').textContent = q ? 'Ask' : monitor ? 'Send & run' : 'Send feedback';
}

/* ---------- library ---------- */
async function loadLibrary() {
  try {
    const data = await api('/api/library'); S.libError = null;
    S.lib = (Array.isArray(data) ? data : []).slice().sort((a, b) => str(b.updated).localeCompare(str(a.updated)));
  } catch (e) { S.lib = S.lib || []; S.libError = e.message; }
  renderLib();
  if (!S.id) renderHome();
}
function libItems() {
  const q = $('lib-filter').value.trim().toLowerCase();
  return (S.lib || []).filter((a) => !q || str(a.title).toLowerCase().includes(q) || str(a.kind).toLowerCase().includes(q));
}
function linkTo(id, cls, kids) {
  return el('a', { class: cls, href: '/a/' + encodeURIComponent(id), 'aria-current': vEq(id, S.id) ? 'page' : null,
    onclick: (e) => { if (e.metaKey || e.ctrlKey || e.shiftKey || e.button) return; e.preventDefault(); go(id); } }, kids);
}
function renderLib() {
  const ul = $('lib-list'); ul.replaceChildren();
  if (!S.lib) { ul.append(el('li', { class: 'lib-empty' }, 'Loading…')); return; }
  $('lib-count').textContent = S.lib.length ? String(S.lib.length) : '';
  const items = libItems();
  if (!items.length) ul.append(el('li', { class: 'lib-empty' }, S.lib.length ? 'No matches.' : (S.libError ? el('button',{class:'btn',type:'button',onclick:loadLibrary},'Retry library') : 'Nothing published yet.')));
  for (const a of items) ul.append(el('li', null, linkTo(a.id, 'lib-item', [
    el('span', { class: 't' }, str(a.title) || 'Untitled'),
    el('span', { class: 's' }, kindLabel(a.kind) + ' · ', timeEl(a.updated))])));
}
function renderHome() {
  document.title = 'Artifacts · Helm';
  $('crumb').textContent = 'Artifacts';
  const wrap = el('div', { class: 'read home' }, el('h1', null, 'Artifacts'),
    el('p', { class: 'subtitle' }, 'Reports, patches and briefs your agents published. Open one to read it, leave feedback or ask a question.'));
  if (!S.lib) wrap.append(el('div', { class: 'sk' }), el('div', { class: 'sk' }), el('div', { class: 'sk' }));
  else if (!S.lib.length) wrap.append(el('div', { class: 'state', style: 'margin-top:28px' },
    S.libError ? ['Couldn’t load the library: ' + S.libError, el('br'), el('button', { class: 'btn', type: 'button', onclick: loadLibrary }, 'Try again')] : 'Nothing has been published yet. When an agent shares an artifact, it shows up here.'));
  else wrap.append(el('ul', { class: 'rows' }, S.lib.map((a) => el('li', null, linkTo(a.id, '', [
    el('span', { class: 'rk' }, kindLabel(a.kind)), el('span', { class: 'rt' }, str(a.title) || 'Untitled'), el('span', { class: 'rd' }, timeEl(a.updated))])))));
  $('main').replaceChildren(wrap);
}

/* ---------- routing ---------- */
function route() {
  const m = location.pathname.match(/^\/a\/([^/]+)\/?$/);
  let id = null; if (m) { try { id = decodeURIComponent(m[1]); } catch (e) { id = m[1]; } }
  setNav(false); closeVersions();
  if (id) openArtifact(id);
  else { stopPoll(); S.id = null; S.art = null; S.sigArticle = ''; $('app').dataset.view = 'home'; renderLib(); renderHome(); $('main').scrollTop = 0; }
}
function go(id) {
  const url = id == null ? '/' : '/a/' + encodeURIComponent(id);
  if (location.pathname !== url) history.pushState(null, '', url);
  route();
}
window.addEventListener('popstate', route);

/* ---------- artifact ---------- */
async function openArtifact(id) {
  const fresh = !vEq(id, S.id);
  if (fresh) {
    S.follow = null; setDrawer(false); stopPoll(); S.id = id; S.art = null; S.filter = null; S.active = null; S.sigArticle = ''; S.pollStart = 0;
    $('c-section').replaceChildren(); restoreDraft();
    $('app').dataset.view = 'artifact'; renderLib();
    $('main').replaceChildren(el('div', { class: 'read', 'aria-busy': 'true' }, el('div', { class: 'sk', style: 'width:90px' }), el('div', { class: 'sk h' }), el('div', { class: 'sk' }), el('div', { class: 'sk' }), el('div', { class: 'sk', style: 'width:60%' })));
    $('thread-list').replaceChildren(); $('c-status').textContent = '';
    $('main').scrollTop = 0;
  }
  const seq = ++S.seq;
  try {
    const a = await api(artPath(id));
    if (seq !== S.seq || !vEq(id, S.id)) return;
    applyArtifact(a, { first: fresh });
  } catch (e) {
    if (seq !== S.seq || !vEq(id, S.id)) return;
    $('main').replaceChildren(el('div', { class: 'read state' }, el('h1', null, 'Couldn’t open this artifact'), el('p', null, e.message),
      el('button', { class: 'btn', type: 'button', onclick: () => openArtifact(id) }, 'Try again'), ' ',
      el('button', { class: 'btn ghost', type: 'button', onclick: () => go(null) }, 'Back to library')));
  }
}
function applyArtifact(a, opt) {
  opt = opt || {};
  const prev = S.art; S.art = a;
  const sig = JSON.stringify([a.title, a.subtitle, a.kind, a.version, a.updated, a.sections, [...msgCounts(a)]]);
  if (sig !== S.sigArticle) {
    const main = $('main'); const top = main.scrollTop;
    S.sigArticle = sig; renderArticle(a);
    if (!opt.first) main.scrollTop = top;
    if (prev && !vEq(prev.version, a.version)) announce('Artifact updated to version ' + str(a.version));
  }
  if (opt.first && location.hash.startsWith('#s-')) {
    let h = location.hash.slice(1); try { h = decodeURIComponent(h); } catch (e) {}
    const n = document.getElementById(h); if (n) { S.active = n.dataset.sec; markActive(); requestAnimationFrame(() => n.scrollIntoView({ block: 'start' })); }
  }
  // Keep the library row current without refetching it.
  if (S.lib) { const row = S.lib.find((x) => vEq(x.id, a.id)); if (row) { row.title = a.title; row.updated = a.updated; row.kind = a.kind; } renderLib(); }
  syncSections(a); syncComposerCopy();
  const answeredBefore = prev ? countAnswers(prev) : 0;
  renderThread(a);
  if (opt.first && location.hash.startsWith('#note-')) openNote();
  if (prev && countAnswers(a) > answeredBefore) {
    announce('New reply in Discussion');
    if (narrow.matches && !$('thread').classList.contains('open')) toast('New reply in Discussion');
    if (!pendingCount(a) && $('c-status').classList.contains('ok')) $('c-status').textContent = '';
    const reply = document.getElementById('note-' + S.follow)?.querySelector('.answer:last-child');
    if (reply && (!narrow.matches || $('thread').classList.contains('open'))) reply.scrollIntoView({ block: 'start' });
  }
  schedulePoll();
}
const countAnswers = (a) => (a.messages || []).filter((m) => m.kind === 'answer' && m.runStatus !== 'running').length;

function renderArticle(a) {
  document.title = (str(a.title) || 'Artifact') + ' · Helm';
  $('crumb').textContent = str(a.title) || 'Untitled';
  $('ver-num').textContent = str(a.version);
  const secs = Array.isArray(a.sections) ? a.sections : [];
  const counts = msgCounts(a);
  const art = el('article', { class: 'read', 'aria-labelledby': 'art-title' },
    el('p', { class: 'eyebrow' }, kindLabel(a.kind)),
    el('h1', { class: 'title', id: 'art-title' }, str(a.title) || 'Untitled'),
    a.subtitle ? el('p', { class: 'subtitle' }, str(a.subtitle)) : null,
    el('div', { class: 'meta' }, timeEl(a.updated, 'Updated '), el('span', { class: 'sep', 'aria-hidden': 'true' }, '·'),
      el('button', { class: 'linkish', type: 'button', onclick: (e) => { e.stopPropagation(); toggleVersions(); }, 'aria-label': 'Version ' + str(a.version) + ', show history' }, 'Version ' + str(a.version)),
      el('span', { class: 'sep', 'aria-hidden': 'true' }, '·'), secs.length + (secs.length === 1 ? ' section' : ' sections')),
    secs.length >= 3 ? el('nav', { class: 'toc', 'aria-label': 'Contents' }, el('p', null, 'Contents'),
      el('ol', null, secs.map((s) => el('li', null, el('a', { href: '#' + encodeURIComponent(anchor(s.id)), onclick: (e) => { e.preventDefault(); jumpTo(s.id); } }, str(s.title) || 'Untitled')))))
      : null,
    secs.map((s, i) => {
      const hid = 'h-' + i; const c = counts.get(str(s.id));
      return el('section', { class: 'sec', id: anchor(s.id), 'data-sec': str(s.id), 'aria-labelledby': hid },
        el('div', { class: 'sec-head' }, el('h2', { id: hid }, str(s.title) || 'Untitled'),
          el('div', { class: 'sec-actions' },
            c ? el('button', { class: 'notes' + (c.waiting ? ' wait' : ''), type: 'button', onclick: () => showGroup(s.id) },
              c.waiting ? 'Working…' : c.n + (c.n === 1 ? ' note' : ' notes')) : null,
            el('button', { class: 'btn ghost', type: 'button', 'aria-label': 'Copy link to ' + (str(s.title) || 'section'), onclick: () => copyText(sectionUrl(s.id), 'Section link copied') }, '#'),
            el('button', { class: 'btn ghost', type: 'button', onclick: () => compose(s.id, 'feedback') }, 'Comment'),
            el('button', { class: 'btn ghost', type: 'button', onclick: () => compose(s.id, 'question') }, 'Ask'))),
        el('div', { class: 'md' }, md(s.body, a.kind === 'patch')),
        s.code ? codeBlock(str(s.code), '', a.kind === 'patch') : null);
    }));
  $('main').replaceChildren(art);
  markActive();
}
function msgCounts(a) {
  const m = new Map(); const model = threadModel(a);
  for (const [sec, g] of model) m.set(sec, { n: g.items.length, waiting: g.queue.length > 0 });
  return m;
}
const sectionUrl = (sid) => location.origin + '/a/' + encodeURIComponent(S.id) + '#' + encodeURIComponent(anchor(sid));
function markActive() {
  document.querySelectorAll('.sec').forEach((n) => n.classList.toggle('is-active', S.active != null && n.dataset.sec === str(S.active)));
  document.querySelectorAll('.grp').forEach((n) => n.classList.toggle('is-active', S.active != null && n.dataset.sec === str(S.active)));
}
function jumpTo(sid) {
  S.active = str(sid); markActive();
  const n = document.getElementById(anchor(sid)); scrollToEl(n);
  history.replaceState(null, '', location.pathname + '#' + encodeURIComponent(anchor(sid)));
}

/* ---------- thread ---------- */
// Both a document reply and a subsequent monitor receipt can belong to one note.
function threadModel(a) {
  const groups = new Map(), parents = new Map();
  for (const m of a.messages || []) {
    const key = str(m.section);
    let g = groups.get(key); if (!g) { g = { items: [], queue: [] }; groups.set(key, g); }
    const parent = parents.get(m.replyTo);
    if (parent) parent.answers.push(m);
    else {
      const item = { m, answers: [] };
      g.items.push(item); parents.set(m.id, item);
    }
  }
  for (const g of groups.values()) g.queue = g.items.filter(it =>
    it.m.kind !== 'answer' && (!it.answers.length || it.answers.some(x => x.runStatus === 'running')));
  return groups;
}
const pendingCount = (a) => { let n = 0; for (const g of threadModel(a).values()) n += g.queue.length; return n; };

function renderMsg(m, cur, nested) {
  const k = MSG[m.kind] ? m.kind : 'feedback';
  const meta = el('div', { class: 'msg-meta' }, el('span', { class: 'badge' }, m.runStatus ? 'Review · ' + m.runStatus : k === 'answer' ? 'Helm' : MSG[k]),
    k === 'feedback' ? el('span', { class: 'saved', title: 'Saved with this artifact' }, svg('M3.5 8.5l3 3 6-7'), 'Saved') : null,
    m.version != null && !vEq(m.version, cur) ? el('span', { class: 'ver', title: 'Written on version ' + str(m.version) }, 'v' + str(m.version)) : null,
    nested ? timeEl(m.created) : el('a', {class:'note-link', href:'#note-' + m.id, title:'Link to this note'}, timeEl(m.created)));
  const body = k === 'answer' ? el('div', { class: 'md' }, md(m.text)) : el('p', { class: 'plain' }, str(m.text));
  return el(nested ? 'div' : 'article', { class: (nested ? 'answer ' : 'msg ') + 'k-' + k, 'aria-label': MSG[k] }, meta, body);
}
function renderThread(a) {
  const list = $('thread-list'); const top = list.scrollTop; list.replaceChildren();
  const model = threadModel(a); const secs = Array.isArray(a.sections) ? a.sections : [];
  const titles = new Map(secs.map((s) => [str(s.id), str(s.title) || 'Untitled']));
  const order = secs.map((s) => str(s.id)).concat([...model.keys()].filter((k) => !titles.has(k)));
  let total = 0, shown = 0, waiting = 0;
  for (const key of order) {
    const g = model.get(key); if (!g) continue;
    const items = g.items.filter((it) => S.filter == null || vEq(it.m.version, S.filter));
    total += g.items.length; waiting += g.queue.length;
    if (!items.length) continue;
    shown += items.length;
    list.append(el('section', { class: 'grp', 'data-sec': key, 'aria-label': titles.get(key) || 'Other notes' },
      el('button', { class: 'grp-h', type: 'button', onclick: () => { if (titles.has(key)) { jumpTo(key); if (narrow.matches) setDrawer(false); } } }, titles.get(key) || (key ? 'Section ' + key : 'Whole artifact')),
      items.map((it) => el('div', { class: 'item', id: 'note-' + it.m.id, 'data-note': it.m.id }, renderMsg(it.m, a.version),
        it.answers.map((x) => renderMsg(x, a.version, true)),
        a.monitorTitle && it.m.kind === 'feedback' && it.answers.length && !it.answers.some(x => x.runID)
          ? el('button', { type:'button', class:'btn ghost review', title:a.monitorTitle, onclick:e => reviewNote(it.m.id, e.currentTarget) }, 'Run read-only review') : null,
        it.m.kind !== 'answer' && !it.answers.length ? el('div', { class: 'pending' }, el('span', { class: 'dots', 'aria-hidden': 'true' }, el('i'), el('i'), el('i')), 'Waiting for Helm…') : null))));
  }
  if (!shown) list.append(el('div', { class: 'th-empty' }, S.filter != null
    ? [el('strong', null, 'No notes on version ' + str(S.filter)), 'Notes are tagged with the version they were written on.']
    : [el('strong', null, 'No notes yet'), 'Use Comment or Ask beside any section, or write below. Feedback is saved with this artifact for the agent to read.']));
  list.scrollTop = top;
  const label = total ? String(total) : '';
  $('thread-count').textContent = label; $('handle-count').textContent = label;
  $('handle-wait').hidden = !waiting;
  const chip = $('filter-chip'); chip.replaceChildren();
  if (S.filter != null) chip.append(el('span', { class: 'chip' }, 'v' + str(S.filter), el('button', { type: 'button', 'aria-label': 'Show all versions', onclick: () => setFilter(null) }, '×')));
  markActive();
}
function openNote() {
  const item = document.getElementById(location.hash.slice(1));
  if (!item?.classList.contains('item')) return;
  if (narrow.matches) setDrawer(true);
  S.follow = item.dataset.note;
  requestAnimationFrame(() => (item.querySelector('.answer:last-child') || item).scrollIntoView({block:'start'}));
}
window.addEventListener('hashchange', openNote);
function showGroup(sid) {
  S.active = str(sid); markActive();
  if (narrow.matches) setDrawer(true);
  const g = document.querySelector('.grp[data-sec="' + CSS.escape(str(sid)) + '"]');
  if (g) g.scrollIntoView({ block: 'nearest', behavior: reduceMotion.matches ? 'auto' : 'smooth' });
}

/* ---------- versions ---------- */
function versionList(a) {
  const counts = new Map();
  for (const m of a.messages || []) if (m.kind !== 'answer') counts.set(str(m.version), (counts.get(str(m.version)) || 0) + 1);
  const vs = new Set(Array.from({length:a.version}, (_,i)=>str(i+1))); vs.delete('');
  return [...vs].sort((x, y) => (Number(y) - Number(x)) || y.localeCompare(x)).map((v) => ({ v, n: counts.get(v) || 0 }));
}
async function previewRevision(id, v) {
  closeVersions();
  const dlg = el('dialog', {'aria-label':'Version ' + v});
  const content = el('div', null, 'Loading…');
  dlg.append(el('button', {class:'btn', type:'button', onclick:()=>dlg.close()}, 'Done'), content);
  dlg.addEventListener('close',()=>dlg.remove(),{once:true});
  document.body.append(dlg); dlg.showModal();
  try {
    const prior = await api(artPath(id)+'?version='+encodeURIComponent(v));
    content.replaceChildren(el('div',{class:'eyebrow'}, 'Version ' + v),el('h2',null, prior.title));
    for (const section of prior.sections) content.append(el('h3',null,section.title),el('div',{class:'md'},md(section.body,prior.kind==='patch')), ...(section.code ? [codeBlock(section.code)] : []));
  } catch (e) {content.textContent = 'Could not load this revision.'}
}
function toggleVersions() { if ($('ver-pop').hidden) openVersions(); else closeVersions(); }
function openVersions() {
  if (!S.art) return;
  const pop = $('ver-pop'); const a = S.art;
  const item = (label, sub, val) => el('button', { type: 'button', role: 'menuitemradio', 'aria-checked': String(S.filter === val || (val != null && vEq(S.filter, val))), onclick: () => { setFilter(val); closeVersions(); $('ver-btn').focus(); } }, el('span', null, label), el('small', null, sub));
  pop.replaceChildren(el('h3', null, 'Version history'),
    el('p', null, 'This is version ' + str(a.version) + ', updated ' + rel(a.updated) + '. Notes stay tagged with the version they were written on.'),
    item('All versions', String((a.messages || []).filter((m) => m.kind !== 'answer').length) + ' notes', null),
    versionList(a).flatMap(({ v, n }) => [
      item('v' + v + (vEq(v, a.version) ? ' · current' : ''), n + (n === 1 ? ' note' : ' notes'), v),
      !vEq(v,a.version) ? el('button',{type:'button',onclick:()=>previewRevision(a.id,v)},'Read version ' + v) : null
    ]).filter(Boolean));
  pop.hidden = false; $('ver-btn').setAttribute('aria-expanded', 'true');
  const first = pop.querySelector('button[aria-checked=true]') || pop.querySelector('button'); if (first) first.focus();
}
function closeVersions() { $('ver-pop').hidden = true; $('ver-btn').setAttribute('aria-expanded', 'false'); }
function setFilter(v) { S.filter = v; if (S.art) renderThread(S.art); if (v != null && narrow.matches) setDrawer(true); }
$('ver-btn').addEventListener('click', (e) => { e.stopPropagation(); toggleVersions(); });
$('ver-pop').addEventListener('click', (e) => e.stopPropagation());
document.addEventListener('click', closeVersions);

/* ---------- composer ---------- */
function syncSections(a) {
  const sel = $('c-section'); const keep = sel.value || str((readDraft(S.id) || {}).section);
  const secs = Array.isArray(a.sections) ? a.sections : [];
  sel.replaceChildren(...secs.map((s) => el('option', { value: str(s.id) }, str(s.title) || 'Untitled')));
  if (secs.some((s) => str(s.id) === keep)) sel.value = keep;
  $('c-send').disabled = !secs.length || S.sending;
}
function restoreDraft() {
  const d = readDraft(S.id);
  $('c-text').value = d ? str(d.text) : '';
  setKind(d ? d.kind : 'feedback');
}
function compose(sid, kind) {
  $('c-section').value = str(sid); setKind(kind); writeDraft();
  S.active = str(sid); markActive();
  if (narrow.matches) setDrawer(true);
  showGroup(sid);
  $('c-text').focus({ preventScroll: true });
}
$('c-text').addEventListener('input', writeDraft);
$('c-section').addEventListener('change', () => { writeDraft(); S.active = $('c-section').value; markActive(); });
document.querySelectorAll('input[name=kind]').forEach((r) => r.addEventListener('change', () => { syncComposerCopy(); writeDraft(); }));
$('c-text').addEventListener('keydown', (e) => { if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) { e.preventDefault(); $('composer').requestSubmit(); } });
function postNote(id, payload) {
  ++S.seq; stopPoll();
  return api(artPath(id), { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Helm-Request': '1', Accept: 'application/json' },
    body: JSON.stringify({ version: S.art.version, ...payload }) });
}
async function reviewNote(existingID, button) {
  const id = S.id;
  button.disabled = true; button.textContent = 'Starting…';
  try {
    const res = await postNote(id, { review: true, existingID });
    if (!vEq(id, S.id)) return;
    S.follow = existingID; S.pollStart = Date.now(); applyArtifact(res);
    announce('Review started');
  } catch (error) {
    if (!vEq(id, S.id)) return;
    button.disabled = false; button.textContent = 'Run read-only review';
    toast(error.message); schedulePoll();
  }
}
$('composer').addEventListener('submit', async (e) => {
  e.preventDefault();
  if (S.sending || !S.art) return;
  const status = $('c-status'); const text = $('c-text').value.trim(); const kind = currentKind(); const section = $('c-section').value;
  if (!text) { status.className = 'status err'; status.textContent = kind === 'question' ? 'Write your question first.' : 'Write your feedback first.'; $('c-text').focus(); return; }
  const id = S.id;
  S.sending = true; $('c-send').disabled = true; $('c-send').textContent = 'Saving…'; status.className = 'status'; status.textContent = '';
  try {
    const review = kind === 'feedback' && !!S.art.monitorTitle;
    const res = await postNote(id, { section, kind, text, review });
    if (!vEq(id, S.id)) return;
    if ($('c-text').value.trim() === text) { $('c-text').value = ''; writeDraft(); }
    S.follow = res.messages.findLast(m => m.kind !== 'answer')?.id;
    S.filter = null;
    status.className = 'status ok';
    status.textContent = review ? 'Saved. Running the review…' : 'Saved. Helm is replying…';
    S.pollStart = Date.now();
    if (res && Array.isArray(res.sections)) applyArtifact(res); else await refresh();
    document.getElementById('note-' + S.follow)?.scrollIntoView({ block: 'nearest' });
  } catch (err) {
    if (!vEq(id, S.id)) return;
    schedulePoll(); status.className = 'status err'; status.textContent = err.message + ' Your draft is kept.';
  } finally {
    S.sending = false; syncComposerCopy(); $('c-send').disabled = !(S.art && (S.art.sections || []).length);
  }
});

/* ---------- polling for async answers ---------- */
function stopPoll() { clearTimeout(S.timer); S.timer = 0; }
function schedulePoll() {
  stopPoll();
  if (!S.art || !pendingCount(S.art)) { S.pollStart = 0; return; }
  if (!S.pollStart) S.pollStart = Date.now();
  const age = Date.now() - S.pollStart;
  S.timer = setTimeout(refresh, age < 60000 ? 3000 : age < 300000 ? 8000 : 20000);
}
async function refresh() {
  if (!S.id) return;
  if (document.hidden) { schedulePoll(); return; }
  const id = S.id; const seq = ++S.seq;
  try { const a = await api(artPath(id)); if (seq === S.seq && vEq(id, S.id)) applyArtifact(a); }
  catch (e) { if (vEq(id, S.id)) schedulePoll(); }
}
document.addEventListener('visibilitychange', () => { if (!document.hidden && S.art && !S.sending) refresh(); });

/* ---------- chrome wiring ---------- */
$('copy-btn').addEventListener('click', () => { if (S.id) copyText(location.origin + '/a/' + encodeURIComponent(S.id), 'Link copied'); });
$('lib-btn').addEventListener('click', () => setNav(!$('app').classList.contains('nav-open')));
$('drawer-handle').addEventListener('click', () => setDrawer(!$('thread').classList.contains('open')));
$('scrim').addEventListener('click', () => { setNav(false); setDrawer(false); });
$('lib-filter').addEventListener('input', renderLib);
[$('brand'), $('lib-home')].forEach((n) => n.addEventListener('click', (e) => { if (e.metaKey || e.ctrlKey) return; e.preventDefault(); go(null); loadLibrary(); }));
document.addEventListener('keydown', (e) => {
  if (e.key !== 'Escape') return;
  if (!$('ver-pop').hidden) { closeVersions(); $('ver-btn').focus(); }
  else if ($('app').classList.contains('nav-open')) { setNav(false); $('lib-btn').focus(); }
  else if (narrow.matches && $('thread').classList.contains('open')) { setDrawer(false); $('drawer-handle').focus(); }
});
narrow.addEventListener('change', syncScrim);

syncComposerCopy();
renderLib();
route();
loadLibrary();
})();
</script>
</body>
</html>
"""#
}
