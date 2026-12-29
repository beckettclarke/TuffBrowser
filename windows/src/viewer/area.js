new Promise(done => {
  if (window.__tuffArea) { window.__tuffArea(); done(null); return; }
  const overlay = document.createElement('div'), box = document.createElement('div'), label = document.createElement('span');
  overlay.style.cssText = 'all:initial;position:fixed;inset:0;cursor:crosshair;background:#0005;z-index:2147483647;touch-action:none;user-select:none;overflow:hidden';
  label.style.cssText = 'all:initial;position:absolute;left:50%;top:16px;transform:translateX(-50%);background:#18191a;color:white;font:14px system-ui;padding:8px 15px;border-radius:24px';
  label.textContent = 'Drag to capture an area · Esc to cancel';
  box.style.cssText = 'all:initial;position:absolute;outline:2px solid #5a9dfc;box-shadow:0 0 0 200vmax #0006;pointer-events:none';
  overlay.append(label);
  document.documentElement.append(overlay);
  let start;
  const stop = e => { e.preventDefault(); e.stopImmediatePropagation(); };
  function end(result) {
    removeEventListener('keydown',key,true);
    removeEventListener('blur',cancel);
    overlay.remove();
    delete window.__tuffArea;
    requestAnimationFrame(()=>requestAnimationFrame(()=>done(result)));
  }
  const cancel = window.__tuffArea = () => end(null);
  function key(e) { if (e.key === 'Escape') { stop(e); cancel(); } }
  addEventListener('keydown',key,true);
  addEventListener('blur',cancel);
  overlay.onpointerdown = e => {
    stop(e);
    if (e.button !== 0 || !e.isTrusted) return cancel();
    start = e;
    overlay.setPointerCapture(e.pointerId);
    overlay.style.background = 'transparent';
    label.remove();
    overlay.append(box);
  };
  function rect(e) {
    const x = Math.min(innerWidth,Math.max(0,e.clientX)), y = Math.min(innerHeight,Math.max(0,e.clientY));
    return {x:Math.min(start.clientX,x),y:Math.min(start.clientY,y),width:Math.abs(x-start.clientX),height:Math.abs(y-start.clientY)};
  }
  overlay.onpointermove = e => {
    if(!start) return;
    const r = rect(e);
    Object.assign(box.style,{left:r.x+'px',top:r.y+'px',width:r.width+'px',height:r.height+'px'});
  };
  overlay.onpointercancel = cancel;
  overlay.onpointerup = e => {
    stop(e);
    if (!start || !e.isTrusted) return cancel();
    const r = rect(e);
    if(r.width < 4 || r.height < 4) return cancel();
    r.x += scrollX; r.y += scrollY; r.scale = 1;
    end(r);
  };
})
