html => {
  if (window.__tuffReader) { window.__tuffReader.close(); return; }
  // Use a separate scriptless document for the article and keep its controls
  // out of the article's DOM. Closing restores the original page in place.
  const dialog = document.createElement('dialog');
  dialog.style.cssText = 'all:initial!important;display:flex!important;position:fixed!important;inset:0!important;width:100vw!important;height:100vh!important;background:Canvas!important';
  const host = document.createElement('div');
  host.style.cssText = 'all:initial;display:block;width:100%;height:100%';
  dialog.append(host);
  const shadow = host.attachShadow({mode:'closed'});
  const frame = document.createElement('iframe');
  frame.setAttribute('sandbox','allow-same-origin');
  frame.title = 'Reader';
  frame.style.cssText = 'width:100%;height:100%;border:none';
  const bar = document.createElement('div');
  bar.style.cssText = 'color-scheme:light dark;position:absolute;right:20px;top:10px;padding:5px;display:flex;flex-wrap:wrap;gap:4px;background:Canvas;color:CanvasText;border:1px solid #8885;box-shadow:0 2px 10px #0002;border-radius:12px';
  const sizes = [13,14,15,16,17,18,20,22,24,27,30,34];
  let article, root, paragraphs, part = 0, reading = false, speech;
  function resize(by) {
    if (!root) return;
    const i = sizes.indexOf(parseFloat(root.style.getPropertyValue('--size')));
    root.style.setProperty('--size', sizes[by ? Math.max(0,Math.min(sizes.length-1,i+by)) : 6]+'px');
  }
  function button(label, title, run) {
    const b = document.createElement('button');
    b.style.cssText = 'height:28px;border:none;border-radius:7px;padding:0 9px;font:600 13px system-ui;color:inherit;background:color-mix(in srgb,CanvasText 7%,transparent);cursor:pointer';
    b.textContent = label;
    b.title = title;
    b.setAttribute('aria-label',title);
    b.onclick = run;
    bar.append(b);
    return b;
  }
  button('A−','Smaller text',()=>resize(-1));
  button('A+','Larger text',()=>resize(1));
  button('Aa','Switch font',()=>{ if (root) root.dataset.font = root.dataset.font === 'serif' ? 'sans' : 'serif'; });
  const themes = ['auto','light','sepia','dark'];
  const theme = button('Theme','Switch paper colour',()=>{
    if (root) theme.textContent = root.dataset.theme = themes[(themes.indexOf(root.dataset.theme)+1)%themes.length];
  });
  theme.style.textTransform = 'capitalize';
  function say() {
    if (!reading || part >= paragraphs.length) return stop();
    const current = speech = new SpeechSynthesisUtterance(paragraphs[part]);
    if (root.lang) current.lang = root.lang;
    current.onend = () => { if (current === speech) { ++part; say(); } };
    current.onerror = () => { if (current === speech) stop(); };
    speechSynthesis.speak(current);
  }
  function stop() {
    if (!speech) return;
    speech = null;
    speechSynthesis.cancel();
    reading = false;
    part = 0;
    listen.textContent = 'Listen';
  }
  const listen = button('Listen','Listen to the article',()=>{
    if (!article || !('speechSynthesis' in window)) return;
    if (reading) { speechSynthesis.pause(); reading = false; listen.textContent = 'Resume'; }
    else {
      reading = true;
      listen.textContent = 'Pause';
      if (speech) speechSynthesis.resume(); else say();
    }
  });
  function close() {
    stop();
    dialog.close();
    dialog.remove();
    removeEventListener('pagehide',close);
    delete window.__tuffReader;
  }
  button('×','Close Reader',close);
  dialog.oncancel = close;
  addEventListener('pagehide',close,{once:true});
  frame.onload = () => {
    const doc = frame.contentDocument;
    article = doc?.querySelector('article');
    if (!article) return close();
    root = doc.documentElement;
    paragraphs = article.innerText.split(/\n+/).map(s=>s.trim()).filter(Boolean);
    theme.textContent = root.dataset.theme;
    doc.addEventListener('click',e=>{
      const anchor = e.target.closest('a[href]');
      if (!anchor) return;
      e.preventDefault();
      if (!e.isTrusted) return;
      const url = new URL(anchor.href,location.href);
      if (url.hash && url.origin+url.pathname === location.origin+location.pathname) {
        doc.getElementById(decodeURIComponent(url.hash.slice(1)))?.scrollIntoView();
      } else if (['http:','https:'].includes(url.protocol)) location.assign(url.href);
    },true);
    doc.addEventListener('keydown',e=>{ if(e.key === 'Escape') close(); });
    frame.focus();
  };
  window.__tuffReader = {close,resize};
  frame.srcdoc = html;
  shadow.append(frame,bar);
  document.documentElement.append(dialog);
  dialog.showModal();
}
