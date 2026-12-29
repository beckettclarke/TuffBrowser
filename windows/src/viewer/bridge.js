
// Prompt content includes PDF metadata. Keep it as text, even in the title.
function viewerPrompt(spec) {
  return new Promise(done => {
    const panel = document.createElement('dialog');
    panel.className = 'card viewer-prompt';
    function add(tag, text) {
      const node = document.createElement(tag);
      if (text) node.textContent = text;
      panel.append(node);
      return node;
    }
    add('strong', spec.title);
    if (spec.subtitle) add('p', spec.subtitle).className = 'dim';
    if (spec.message) add('p', spec.message);
    for (const item of spec.items ?? []) add('p', item.text);
    const fields = (spec.fields ?? []).map(field => {
      const input = add('input');
      input.type = field.secure ? 'password' : 'text';
      input.autocomplete = 'off';
      input.placeholder = field.placeholder ?? '';
      input.value = field.text ?? '';
      return input;
    });
    const buttons = add('div');
    function button(label, value, danger) {
      const b = document.createElement('button');
      b.textContent = label;
      if (danger) b.className = 'danger';
      b.onclick = () => panel.close(value);
      buttons.append(b);
    }
    if (spec.alternate) button(spec.alternate, 'other');
    if (spec.cancel !== null) button('Cancel', '');
    button(spec.confirm + (spec.destructive ? '  Ctrl+↵' : '  ↵'), 'ok', spec.destructive);
    panel.onkeydown = e => {
      e.stopPropagation();
      if (e.key === 'Enter' && e.target.localName !== 'button') {
        e.preventDefault();
        if (!spec.destructive || e.ctrlKey) panel.close('ok');
      }
    };
    panel.onclose = () => {
      panel.remove();
      done({confirmed:panel.returnValue === 'ok', alternate:panel.returnValue === 'other', fields:fields.map(f => f.value)});
    };
    document.body.append(panel);
    panel.showModal();
    fields[0]?.focus();
  });
}
heard.toast = ({text}) => {
  const note = document.createElement('div');
  note.className = 'pill card';
  note.setAttribute('role','status');
  note.style.cssText = 'position:fixed;bottom:65px;left:50%;transform:translateX(-50%);padding:10px 16px;z-index:10000;pointer-events:none';
  note.textContent = text;
  document.body.append(note);
  setTimeout(() => note.remove(), 3000);
};
