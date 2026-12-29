({key, text}) => {
  const web = window.chrome.webview;
  const send = (action, body = {}) => web.postMessage({...body, tuff:'viewer', key, do:action});
  const edit = document.createElement('button');
  edit.className = 'pill';
  edit.textContent = 'Edit';
  document.querySelector('.bar-right').append(edit);
  const dialog = document.createElement('dialog');
  dialog.style.cssText = 'padding:0;width:94vw;height:91vh;border:1px solid #8886;border-radius:14px;color:CanvasText;background:Canvas;box-shadow:0 10px 45px #0005';
  const field = document.createElement('textarea');
  field.setAttribute('aria-label','File contents');
  field.spellcheck = false;
  field.wrap = 'off';
  field.style.cssText = 'display:block;width:100%;height:calc(100% - 58px);padding:16px;box-sizing:border-box;background:transparent;color:inherit;resize:none;outline:none;border:0;border-bottom:1px solid #8885;font:14px/1.6 Consolas,monospace;tab-size:4';
  const controls = document.createElement('div'), note = document.createElement('span');
  controls.style.cssText = 'display:flex;gap:10px;align-items:center;padding:10px 14px';
  note.style.cssText = 'flex:1;font:13px system-ui';
  note.setAttribute('role','status');
  controls.append(note);
  dialog.append(field,controls);
  document.body.append(dialog);
  function action(label, run) {
    const b = document.createElement('button');
    b.className = 'pill';
    b.textContent = label;
    b.onclick = run;
    controls.append(b);
    return b;
  }
  const original = text.replace(/\r\n?/g,'\n');
  const dirty = () => dialog.open && field.value !== original;
  let discarding = false;
  const cancel = action('Cancel', () => {
    if (dirty() && !discarding) {
      cancel.textContent = 'Discard changes';
      note.textContent = 'Your edits haven’t been saved.';
      discarding = true;
      return;
    }
    dialog.close();
    send('dirty',{on:false});
  });
  const copy = action('Save a copy…', () => send('copyTextFile',{text:field.value}));
  const save = action('Save  Ctrl+S', () => {
    if (!dirty() || field.readOnly) return;
    save.disabled = copy.disabled = cancel.disabled = field.readOnly = true;
    note.textContent = 'Saving…';
    send('writeText',{text:field.value});
  });
  const reset = () => {
    discarding = false;
    note.textContent = '';
    cancel.textContent = 'Cancel';
    save.disabled = !dirty();
  };
  field.oninput = () => { reset(); send('dirty',{on:dirty()}); };
  edit.onclick = () => {
    field.value = original;
    dialog.showModal();
    reset();
    field.focus();
  };
  window.tuffSave = () => dialog.open ? save.click() : send('copyTextFile',{text});
  dialog.onkeydown = e => {
    e.stopPropagation();
    if (e.ctrlKey && e.key.toLowerCase() === 's') { e.preventDefault(); save.click(); }
  };
  dialog.oncancel = e => { e.preventDefault(); cancel.click(); };
  addEventListener('beforeunload', e => { if (dirty()) e.preventDefault(); });
  web.addEventListener('message', ({data}) => {
    if (data.viewer !== 'reply') return;
    if (data.ok && data.saved) {
      dialog.close();
      send('dirty',{on:false});
      location.reload();
    } else {
      save.disabled = copy.disabled = cancel.disabled = field.readOnly = false;
      note.textContent = data.error || (data.ok ? 'Saved a copy' : '');
    }
  });
}
