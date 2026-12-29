(() => {
'use strict';
const $ = selector => document.querySelector(selector);
const web = window.chrome.webview;
const send = (cmd, args = {}) => web.postMessage({cmd, ...args});
const nav = $('nav'), panes = $('#panes'), layer = $('#layer'), menu = $('#menu');
const query = $('#query'), results = $('#results'), needle = $('#needle');
const byId = (items, id) => items.find(item => item.id === id);
const selected = () => byId(state.tabs, state.selected);
const clamp = (v, a, b) => Math.max(a, Math.min(b, v));
const element = (tag, content) => {
  const el = document.createElement(tag);
  if (content != null) el.textContent = content;
  return el;
};
function icon(name) {
  const ns = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(ns, 'svg');
  const use = document.createElementNS(ns, 'use');
  use.setAttribute('href', document.getElementById('i-' + name) ? '#i-' + name : '#i-command');
  svg.setAttribute('aria-hidden','true');
  svg.append(use);
  return svg;
}
let state = {tabs:[], profiles:[], folders:[], spaces:[], extensions:[], commands:[], bookmarks:[], split:[]};
let overlay = '', command = new Map(), drag = null, peeking = false;

// WebView2 positions are CSS pixels. The host scales the edges once, at the
// window's current DPI. A child's own resize must not cause a layout loop.
let lastLayout;
function layout() {
  const slots = overlay ? [] : Array.from(panes.querySelectorAll('[data-pane]'), slot => {
    const {x, y, width, height} = slot.getBoundingClientRect();
    return {id:slot.dataset.pane, x, y, width, height};
  }).filter(p => p.width > 0 && p.height > 0);
  const message = {panes:slots, scale:devicePixelRatio};
  const encoded = JSON.stringify(message);
  if (encoded !== lastLayout) send('layout', message);
  lastLayout = encoded;
}
new ResizeObserver(layout).observe(panes);
function revealTab() {
  nav.querySelector('[data-cmd=select][aria-pressed=true]')?.scrollIntoView({block:'nearest',inline:'nearest'});
}
window.addEventListener('resize', () => {
  layout();
  if (state.horizontal) revealTab();
  if (overlay === 'menu') placeMenu();
});

window.tuffRender = next => {
  const prev = state;
  for (const key of ['tabs','profiles','spaces','folders','extensions','bookmarks','commands','split']) next[key] ??= [];
  state = next;
  command = new Map(next.commands.map(c => [c.id,c]));
  document.body.className = next.class;
  if (!document.body.matches('.collapsed.peek,.hide-top')) peeking = false;
  document.body.classList.toggle('peeking',peeking);
  if (!drag) document.body.style.cssText = next.style;
  if (next.tools !== prev.tools) {
    const scroll = ['.rows','.favs','.spaces','.bookmarks'].map(s => {
      const el = nav.querySelector(s);
      return [s,el?.scrollLeft || 0,el?.scrollTop || 0];
    });
    nav.innerHTML = next.tools;
    for (const [s,x,y] of scroll) {
      if (s !== '.rows' || prev.currentSpace === next.currentSpace) nav.querySelector(s)?.scrollTo(x,y);
    }
    if (prev.selected !== next.selected || prev.class !== next.class) revealTab();
    if (prev.currentSpace !== next.currentSpace) $('.spaces [aria-pressed=true]')?.scrollIntoView({block:'nearest',inline:'nearest'});
  }
  if (next.panes !== prev.panes) panes.innerHTML = next.panes;
  for (const logo of document.querySelectorAll('.logo:empty')) logo.append($('#mark').content.cloneNode(true));
  if (prev.selected !== next.selected && !$('#find').hidden) endFind(false,prev.selected);
  layout();
};

function show(name) {
  if (name !== 'menu') endPageContext();
  overlay = name;
  layer.hidden = !name;
  $('#browser').inert = !!name;
  for (const card of layer.children) card.hidden = card.id !== name;
  layout();
}
function dismiss(focus = true) {
  clearTimeout(suggestTimer);
  show('');
  results.replaceChildren();
  menu.replaceChildren();
  if (focus) {
    if (!$('#find').hidden) needle.focus();
    else send('focusPage');
  }
}
function escape() {
  if (overlay === 'prompt') answer(false);
  else if (overlay === 'welcome') finishSetup();
  else if (overlay) dismiss();
  else if (!$('#find').hidden) endFind(true);
  else if (peeking) peek(false);
}
layer.addEventListener('pointerdown', e => {
  if (e.target === layer && ['palette','menu'].includes(overlay)) dismiss();
});

// The field remains mounted during host refreshes and incoming suggestions.
// A late reply may fill the list only for the request that's still being edited.
let mode, typed, choices, index, suggestTimer, remote, editingAddress;
function palette(kind, seed) {
  if (overlay === 'palette' && kind === mode && seed == null) return dismiss();
  mode = kind;
  show('palette');
  $('#mode').textContent = {openLocation:'Current Tab', newTab:'New Tab', split:'Split View'}[mode];
  query.value = seed ?? (mode === 'openLocation' ? selected()?.url || '' : '');
  if (query.value === 'about:blank') query.value = '';
  query.focus();
  if (seed == null) query.select();
  suggest(seed ?? '');
  editingAddress = mode === 'openLocation' && !!query.value && seed == null;
}
function suggest(value) {
  editingAddress = false;
  typed = value;
  remote = [];
  index = 0;
  fillResults();
  clearTimeout(suggestTimer);
  suggestTimer = setTimeout(() => send('suggest',{query:typed}), 55);
}
query.oninput = e => { if (!e.isComposing) suggest(query.value); };
query.oncompositionend = () => suggest(query.value);
const engineNames = {
  google:'Google', duckduckgo:'DuckDuckGo', bing:'Bing', brave:'Brave Search',
  ecosia:'Ecosia', kagi:'Kagi', startpage:'Startpage', perplexity:'Perplexity'
};
function fillResults() {
  const q = typed.trim().toLowerCase(), split = mode === 'split';
  const words = q.split(/\s+/);
  const matches = text => words.every(w => text.toLowerCase().includes(w));
  const items = [], seen = new Set();
  function add(title, detail, symbol, action, args = {}, keys = '') {
    const key = args.url || (action + '/' + (args.id ?? ''));
    if (!title || seen.has(key)) return;
    seen.add(key);
    items.push({title, detail, symbol, action, args, keys});
  }
  const eligible = t => t && t.url && t.url !== 'about:blank' && t.id !== state.selected && (!split || !state.split.includes(t.id));
  const tabs = state.tabs.filter(t => eligible(t) && matches(t.title+' '+t.url));
  tabs.sort((a,b) => b.lastActive - a.lastActive);
  const addTab = t => add(t.title || t.url,split ? 'Open in Split View' : q ? 'Switch to Tab' : 'Recent Tab','globe',split ? 'split' : 'select',{id:t.id,url:t.url});
  if (split) tabs.slice(0,8).forEach(addTab);
  const commands = !split && q.length >= 2 ? state.commands.filter(c => !/\d$/.test(c.id) && matches(c.title+' '+c.group))
      .sort((a,b) => Number(b.title.toLowerCase().startsWith(q))-Number(a.title.toLowerCase().startsWith(q)) || a.title.length-b.title.length) : [];
  const addCommand = c => add(c.title.replace(/…$/,''),c.group,c.symbol,c.id,{},c.keys);
  if (commands[0]?.title.replace(/…$/,'').toLowerCase() === q) addCommand(commands[0]);
  if (q) {
    const direct = /^(?:[a-z][\w+.-]*:|localhost\b)|^\S+\.\S+$/.test(q);
    // Replace the instant row when Swift resolves the same input. Explicit
    // schemes and Windows paths still go through the host's address handler.
    const input = typed.trim();
    const primary = remote.find(item => item.primary && item.title === input && item.url);
    const resolved = /^(?:[a-z][\w+.-]*:|\\\\)/i.test(input) ? null : primary;
    const detail = direct ? 'Go to Address' : 'Search '+(engineNames[state.engine] || 'the web');
    add(input, resolved?.subtitle || detail, resolved?.symbol || (direct ? 'arrow.up.right' : 'magnifyingglass'),
        'navigate',{url:resolved?.url || input});
    if (primary) seen.add(primary.url);
  }
  if (!split && state.search?.openTabSuggestions !== false) tabs.slice(0,q ? 2 : 4).forEach(addTab);
  commands.slice(0,3).forEach(addCommand);
  if (!split && q.length >= 2) for (const s of state.spaces.filter((s,i) => i !== state.currentSpace && matches(s.name)).slice(0,2)) {
    add(s.name,'Space',s.icon,'space',{id:s.id});
  }
  for (const item of remote) {
    if (item.id) {
      const tab = byId(state.tabs,item.id);
      if (eligible(tab)) addTab(tab);
    } else if (item.url) add(item.title || item.url,item.subtitle || item.url,item.symbol || 'clock','navigate',{url:item.url});
  }
  if (state.search?.bookmarkSuggestions !== false) {
    for (const b of state.bookmarks) {
      if (items.length >= 8) break;
      if (b.url && matches(b.title+' '+b.url)) add(b.title || b.url,'Bookmark','star','navigate',{url:b.url});
    }
  }
  if (!items.length && !split) ['history','bookmarks','downloads','settings'].forEach(id => {
    if (command.has(id)) addCommand(command.get(id));
  });
  choices = items.slice(0,8);
  results.replaceChildren();
  choices.forEach((item,i) => {
    const row = element('button');
    row.id = 'result-'+i;
    row.setAttribute('role','option');
    row.tabIndex = -1;
    const site = item.args.id && nav.querySelector('[data-tab="'+CSS.escape(String(item.args.id))+'"] .site');
    row.append(site?.cloneNode(true) || icon(item.symbol),element('span',item.title));
    if (item.detail && item.detail !== item.title) row.append(element('small','— '+item.detail));
    if (item.keys) row.append(element('kbd',item.keys));
    row.append(icon('return'));
    row.onpointermove = e => { if (e.movementX || e.movementY) highlight(i); };
    row.onpointerdown = e => e.preventDefault();
    row.onclick = e => accept(i,e.ctrlKey);
    row.onauxclick = e => { if (e.button===1) accept(i,true); };
    results.append(row);
  });
  highlight(Math.min(index,choices.length-1));
}
function highlight(at) {
  if (!choices.length) { query.removeAttribute('aria-activedescendant'); return; }
  index = (at + choices.length) % choices.length;
  Array.from(results.children).forEach((el,i) => el.setAttribute('aria-selected',String(i===index)));
  query.setAttribute('aria-activedescendant','result-'+index);
  results.children[index].scrollIntoView({block:'nearest'});
}
function accept(i, background = false) {
  const choice = choices[i];
  if (!choice) return;
  dismiss(false);
  if (choice.action === 'navigate') {
    const tab = selected();
    const current = tab && !background && (mode === 'openLocation' ||
      (mode === 'newTab' && (!tab.url || tab.url === 'about:blank')));
    return send(mode === 'split' ? 'split' : current ? 'go' : 'open',{url:choice.args.url,background});
  }
  run(choice.action, choice.args.id ? {id:choice.args.id} : {});
}
query.onkeydown = e => {
  if (e.isComposing) return;
  if (e.key === 'ArrowUp' || e.key === 'ArrowDown' || e.key === 'Tab') {
    e.preventDefault();
    editingAddress = false;
    highlight(index + (e.key === 'ArrowUp' || e.shiftKey ? -1 : 1));
  } else if (e.key === 'Enter') {
    e.preventDefault();
    if (editingAddress) {
      dismiss(false);
      return send(e.ctrlKey ? 'open' : 'go',{url:query.value,background:e.ctrlKey});
    }
    accept(index,e.ctrlKey);
  }
};

// A find bar changes the page rectangle. It never hides the document.
function find(backwards = false) {
  if (!needle.value) $('#count').textContent = '';
  send('findText',{id:state.selected,text:needle.value,backwards});
}
function openFind() {
  $('#find').hidden = false;
  layout();
  needle.focus();
  needle.select();
}
function endFind(focus, id = state.selected) {
  $('#find').hidden = true;
  $('#count').textContent = '';
  if (id) send('findText',{id,text:'',backwards:false});
  layout();
  if (focus) send('focusPage');
}
needle.oninput = () => find();
needle.onkeydown = e => {
  if (e.key === 'Enter' && !e.isComposing) { e.preventDefault(); find(e.shiftKey); }
};

let promptInfo;
const pending = [];
function prompt(info, callback) {
  if (promptInfo) { pending.push([info,callback]); return; }
  promptInfo = {info,callback};
  show('prompt');
  $('#title').textContent = info.title || 'Tuff';
  $('#message').textContent = info.message || '';
  $('.badge').replaceChildren(icon(info.symbol || (info.destructive ? 'exclamationmark.triangle.fill' : 'info.circle')));
  const fields = $('#fields');
  fields.replaceChildren();
  for (const field of info.fields || []) {
    const label = element('label',field.label || '');
    if (Array.isArray(field.choices)) {
      const select = element('select');
      field.choices.forEach((title, i) => select.add(new Option(title, String(i))));
      label.append(select);
      fields.append(label);
      continue;
    }
    const input = element('input');
    input.type = field.secure ? 'password' : 'text';
    input.autocomplete = field.secure ? 'new-password' : 'off';
    input.value = field.value || '';
    label.append(input);
    fields.append(label);
  }
  if (info.checkbox) {
    const label = element('label',info.checkbox), check = element('input');
    check.type = 'checkbox';
    check.checked = !!info.checked;
    label.prepend(check);
    fields.append(label);
  }
  const confirm = $('[data-cmd=confirm]'), cancel = $('[data-cmd=cancel]');
  confirm.replaceChildren(element('span',info.confirm || 'OK'),element('kbd',info.destructive ? 'Ctrl + Enter' : 'Enter'));
  confirm.classList.toggle('destructive',!!info.destructive);
  cancel.hidden = info.cancel === null;
  cancel.replaceChildren(element('span',info.cancel || 'Cancel'),element('kbd','Esc'));
  const field = fields.querySelector('input:not([type=checkbox]),select');
  (field || (info.destructive ? $('#prompt') : confirm)).focus();
  field?.select?.();
}
function answer(accepted) {
  if (!promptInfo) return;
  const {callback} = promptInfo;
  const values = Array.from($('#fields').querySelectorAll('input,select'),el => el.type==='checkbox' ? String(el.checked) : el.value);
  $('#fields').replaceChildren();
  promptInfo = null;
  dismiss(false);
  if (callback) { if (accepted) callback(values); else send('focusPage'); }
  else send('promptResult',{accepted,values});
  if (pending.length) prompt(...pending.shift());
}
function naming(cmd,args = {}) {
  const names = {newFolder:'New Folder',newSpace:'New Space',newProfile:'New Profile',rename:'Rename Tab',renameFolder:'Rename Folder'};
  const rename = cmd.startsWith('rename');
  const item = cmd==='renameFolder' ? byId(state.folders,args.id) : byId(state.tabs,args.id || state.selected);
  const value = rename ? item?.name || item?.title : '';
  prompt({title:names[cmd],symbol:command.get(cmd)?.symbol || 'pencil',fields:[{label:'Name',value}],confirm:rename?'Save':'Create'}, ([name]) => {
    send(cmd,rename ? {id:item?.id,title:name.trim()} : {...args,name:name.trim() || names[cmd]});
  });
}

let setupStep;
function welcome(step) {
  setupStep = step;
  show('welcome');
  $('#welcome').querySelectorAll('section').forEach((s,i) => s.hidden = i!==step);
  const next = $('[data-cmd=setupNext]');
  next.replaceChildren(element('span',step ? 'Start Browsing' : 'Continue'),element('kbd','Enter'));
  $('[data-cmd=setupBack]').textContent = step ? 'Back' : 'Skip Setup';
  for (const option of $('.choices').children) option.setAttribute('aria-pressed',String((option.dataset.cmd==='horizontal')===!!state.horizontal));
  next.focus();
}
function finishSetup(page) {
  dismiss(false);
  send('welcomeDone');
  if (page) send('settings',{page});
  else send('focusPage');
}


// All menu labels and shortcuts follow the host's command table. A submenu
// replaces its parent in place, so deep folders still fit in small windows.
let menuPoint, stack, pageContext = false;
function endPageContext(command) {
  if (!pageContext) return;
  pageContext = false;
  send('pageContextResult', {command});
}
function menuItems(name, target) {
  const rows = [];
  const row = (title, symbol, action, keys = '') => rows.push({title,symbol,action,keys});
  const line = () => { if (rows.at(-1)) rows.push(null); };
  function item(cmd, args = {}, label, symbol, enabled = true) {
    const c = command.get(cmd);
    if (!c && !label) return;
    row(label || c.title,symbol || c?.symbol,enabled ? () => run(cmd,args) : null,c?.keys);
  }
  const group = ids => ids.split(' ').forEach(id => id==='|' ? line() : item(id));
  const sub = (title,symbol,name,id) => row(title,symbol,() => openMenu(name,id),'>');
  const space = state.spaces[state.currentSpace];
  const tab = byId(state.tabs,target);
  const folder = byId(state.folders,target);
  switch (name) {
    case 'pageContext':
      for (const entry of target) {
        if (!entry) { line(); continue; }
        if (entry.children?.length) sub(entry.title, 'folder', 'pageContext', entry.children);
        else row(entry.title, entry.checked ? 'checkmark' : 'command',
          Number.isInteger(entry.command) ? () => endPageContext(entry.command) : null, entry.keys);
      }
      if (stack.length === 1) {
        line();
        item('autofill', {}, 'Fill Saved Details…', 'key.fill');
        sub('Page', 'doc', 'pageMenu');
      }
      break;
    case 'menu':
      group('newTab newWindow newIncognito openFile |');
      sub('History','clock','historyMenu');
      sub('Bookmarks','star','bookmarksMenu');
      item('downloads',{},'Downloads');
      sub('Extensions','puzzlepiece.extension','extensionsMenu');
      line();
      sub('Page','doc','pageMenu');
      sub('View','macwindow','viewMenu');
      sub('Spaces','square.stack.3d.up','spacesMenu');
      sub('Window','macwindow.on.rectangle','windowMenu');
      sub('Help','questionmark.circle','helpMenu');
      line(); group('settings checkUpdates about | quit');
      break;
    case 'addMenu': group('newTab newFolder newSpace | newWindow newIncognito | extensions settings'); break;
    case 'historyMenu': group('back forward | reopenTab reopenWindow | history clearHistory import'); break;
    case 'bookmarksMenu':
      group('bookmark bookmarks');
      item('bookmarksBar',{},state.showBookmarks?'Hide Bookmarks Bar':'Show Bookmarks Bar');
      group('newBookmarkFolder | importBookmarks exportBookmarks |');
      for (const b of state.bookmarks) if (b.url) item('open',{url:b.url},b.title || b.url,'bookmark');
      break;
    case 'extensionsMenu':
      for (const e of state.extensions) item('extension',{id:e.id},e.name,'puzzlepiece.extension');
      line(); group('extensions toggleSidePanel'); break;
    case 'pageMenu':
      item('autofill', {}, 'Fill Saved Details…', 'key.fill');
      group('copyLink copyCleanLink copyMarkdown bookmark | reader translate pictureInPicture | find print share savePage screenshot viewSource | zoomIn zoomOut zoomReset | installApp devTools');
      break;
    case 'addressMenu': group('openLocation pasteAndGo | copyLink copyCleanLink copyMarkdown'); break;
    case 'viewMenu':
      if (!state.horizontal) item('toggleSidebar');
      else item('toggleTopBar',{},state.hideTop?'Show the Top Bar':'Hide the Top Bar');
      item('toggleLayout',{},state.horizontal?'Vertical Tabs':'Horizontal Tabs');
      item('split');
      if (state.split.length) group('splitSwap splitFocus splitClose');
      line(); group('fullScreen');
      break;
    case 'windowMenu': group('minimize maximize reopenWindow | taskManager allToFront | closeWindow'); break;
    case 'helpMenu': group('whatsNew welcome shortcuts'); break;
    case 'spacesMenu':
      if (!state.private) {
        state.spaces.forEach((s,i) => row(s.name,s.id===space?.id ? 'checkmark' : s.icon,() => send('space',{id:s.id}),command.get('space'+(i+1))?.keys));
        line();
        sub('Profile','person','profilesMenu');
        item('newSpace');
        item('settings',{page:'spaces'},'Manage Spaces & Profiles…','paintpalette');
      }
      group('newFolder newTab'); break;
    case 'profilesMenu':
      for (const p of state.profiles) item('setProfile',{id:p.id},p.name,p.id===space?.profile?'checkmark':'person');
      line(); item('newProfile',{},'New Profile…','person.badge.plus'); break;
    case 'tabMenu':
      if (!tab) break;
      if (!state.unified && !tab.favorite) item('pin',{id:target},tab.pinned?'Unpin Tab':'Pin Tab',tab.pinned?'pin.slash':'pin');
      if (tab.favorite) item('move',{id:target,section:'tabs'},'Remove from Favourites','star.slash');
      else item('favorite',{id:target});
      if (!tab.favorite) {
        sub('Add to Folder','folder','moveFolder',target);
        if (tab.folder) item('takeOut',{id:target},'Remove from Folder','folder.badge.minus');
        if (state.spaces.length>1) sub('Move to Space','square.stack.3d.up','moveSpace',target);
      }
      line();
      if (state.split.includes(target)) {
        if (state.split.length>2) item('splitLeave',{id:target},'Remove from Split View','rectangle.badge.minus');
        group('splitSwap splitClose');
      } else if (target===state.selected) item('split');
      else if (state.selected) item('split',{id:target},state.split.length?'Add to Split View':'Open in Split View');
      line();
      item('rename',{id:target});
      if (tab.customTitle) row('Use Page Title','arrow.uturn.left',() => send('rename',{id:target,title:''}));
      item('duplicate',{id:target});
      if (target===state.selected) group('reload copyLink');
      item('mute',{id:target},tab.muted?'Unmute Tab':'Mute Tab',tab.muted?'speaker.wave.2':'speaker.slash');
      line();
      if (tab.pinned || tab.favorite) {
        item('close',{id:target},'Unload Tab','minus.circle');
        row(tab.favorite?'Delete Favourite':'Delete Pinned Tab','trash',() => prompt({
          title:tab.favorite?'Delete favourite?':'Delete pinned tab?',message:tab.title,destructive:true,confirm:'Delete'
        },() => send('remove',{id:target})));
      } else {
        item('close',{id:target},'Close Tab','xmark');
        group('closeDuplicates');
      }
      break;
    case 'moveSpace':
      for (const s of state.spaces) if (s.id!==space.id) item('move',{id:target,space:s.id},s.name,s.icon);
      break;
    case 'moveFolder':
      for (const f of state.folders) if (f.id!==tab?.folder) item('move',{id:target,folder:f.id},f.name,'folder.fill');
      line();
      item('newFolder',{tabs:[target]},'New Folder…','folder.badge.plus'); break;
    case 'folderMenu':
      for (const f of state.folders) if (f.parent===target) sub(f.name,'folder.fill','folderMenu',f.id);
      for (const t of state.tabs) if (t.folder===target) item('select',{id:t.id},t.title,t.id===state.selected?'checkmark':'globe');
      line();
      sub('Edit Folder','pencil','folderEdit',target); break;
    case 'folderEdit':
      if (!folder) break;
      item('toggleFolder',{id:target},folder.open?'Collapse Folder':'Expand Folder','folder.fill');
      item('renameFolder',{id:target},'Rename Folder…','pencil');
      item('newFolder',{folder:target},'New Subfolder…','folder.badge.plus');
      line(); item('ungroup',{id:target},'Remove Folder and Keep Tabs','folder.badge.minus');
      break;
  }
  if (!rows.at(-1)) rows.pop();
  return rows;
}
function openMenu(name, target, point) {
  if (point) { menuPoint=point; stack=[]; }
  stack.push({name,target});
  const rows = menuItems(name,target);
  if (stack.length>1) rows.unshift({title:'Back',symbol:'chevron.left',action:menuBack,keys:'<'},null);
  show('menu');
  menu.replaceChildren();
  for (const item of rows) {
    if (!item) { menu.append(element('hr')); continue; }
    const button = element('button');
    button.setAttribute('role','menuitem');
    button.disabled = !item.action;
    button.append(icon(item.symbol),element('span',item.title));
    const sub = item.keys==='>';
    if (sub) { button.setAttribute('aria-haspopup','menu'); button.append(icon('chevron.right')); }
    else if (item.keys && item.keys!=='<') button.append(element('small',item.keys));
    button.onclick = () => {
      if (name === 'pageContext' && !sub && item.keys !== '<') {
        item.action();
        dismiss(false);
      } else {
        if (!sub && item.keys!=='<') dismiss(false);
        item.action();
      }
    };
    menu.append(button);
  }
  menu.scrollTop = 0;
  placeMenu();
  menu.focus({preventScroll:true});
}
function menuBack() {
  stack.pop();
  const prev = stack.pop();
  if (prev) openMenu(prev.name,prev.target);
  else dismiss();
}
function placeMenu() {
  menu.style.left = clamp(menuPoint.x,6,innerWidth-menu.offsetWidth-6)+'px';
  menu.style.top = clamp(menuPoint.y,6,innerHeight-menu.offsetHeight-6)+'px';
}
menu.onkeydown = e => {
  const rows = Array.from(menu.querySelectorAll('button:enabled'));
  const at = rows.indexOf(document.activeElement);
  if (e.key==='ArrowLeft') menuBack();
  else if (e.key==='ArrowRight') rows[at]?.matches('[aria-haspopup]') && rows[at].click();
  else if (e.key==='ArrowDown' || e.key==='ArrowUp') {
    const next = e.key==='ArrowDown' ? at+1 : (at<0 ? -1 : at-1);
    rows[(next+rows.length)%rows.length]?.focus();
  } else return;
  e.preventDefault();
};
function point(button) {
  const r = button?.getBoundingClientRect();
  return r?.width ? {x:r.left,y:r.bottom+3} : {x:8,y:8};
}
function run(cmd, args = {}) {
  switch (cmd) {
    case 'rename': case 'renameFolder': case 'newSpace': case 'newProfile': case 'newFolder': return naming(cmd,args);
    case 'findNext': case 'findPrevious': return find(cmd==='findPrevious');
    case 'endFind': return endFind(true);
    case 'searchPane':
      send('select', {id:args.id});
      return palette('openLocation','');
    case 'confirm': case 'cancel': return answer(cmd==='confirm');
    case 'vertical': case 'horizontal':
      if ((cmd==='horizontal')!==state.horizontal) send('toggleLayout');
      for (const b of $('.choices').children) b.setAttribute('aria-pressed', String(b.dataset.cmd===cmd));
      return;
    case 'setupNext': return setupStep ? finishSetup() : welcome(1);
    case 'setupBack': return setupStep ? welcome(0) : finishSetup();
    case 'setup': return finishSetup(args.page);
    default: send(cmd,args);
  }
}
document.addEventListener('click', e => {
  const button = e.target.closest('button[data-cmd]');
  if (!button) return;
  const {cmd,id,folder,index,page} = button.dataset;
  const target = id || folder || button.closest('[data-tab]')?.dataset.tab;
  if (cmd.endsWith('Menu')) return openMenu(cmd,target,point(button));
  if (cmd==='bookmarkOpen') return send('open',{url:state.bookmarks[index].url,ctrl:e.ctrlKey,shift:e.shiftKey});
  if (cmd==='select') return send(cmd,{id:target,ctrl:e.ctrlKey,shift:e.shiftKey});
  run(cmd,target ? {id:target} : page ? {page} : {});
});
nav.addEventListener('auxclick', e => {
  if (e.button!==1) return;
  const tab=e.target.closest('[data-tab]'), bookmark=e.target.closest('[data-index]');
  if (tab) send('close',{id:tab.dataset.tab});
  if (bookmark) send('open',{url:state.bookmarks[bookmark.dataset.index].url,background:true});
});
document.addEventListener('contextmenu', e => {
  if (e.target.matches('input')) return;
  e.preventDefault();
  if (overlay) return;
  const tab=e.target.closest('[data-tab]'), folder=e.target.closest('[data-folder]');
  const type = tab?'tabMenu' : folder?'folderEdit' : e.target.closest('.address')?'addressMenu' :
    e.target.closest('.bookmarks')?'bookmarksMenu' : e.target.closest('.spaces,.space')?'spacesMenu':'addMenu';
  openMenu(type,tab?.dataset.tab || folder?.dataset.folder,{x:e.clientX,y:e.clientY});
});


// Native page views sit above this document. Pointer capture keeps the divider
// under the pointer even when dragging across an adjacent page's rectangle.
function sizePair(el, x) {
  const left = el.previousElementSibling, right = el.nextElementSibling;
  const total = Number(left.style.flexGrow) + Number(right.style.flexGrow);
  const start = left.getBoundingClientRect().left;
  const width = right.getBoundingClientRect().right-start-el.offsetWidth;
  const min = Math.min(.4,100/width);
  const fraction = clamp((x-start-el.offsetWidth/2)/width,min,1-min);
  left.style.flexGrow = total*fraction;
  right.style.flexGrow = total*(1-fraction);
  layout();
}
function saveSplit() {
  send('splitWeights',{weights:Array.from(panes.querySelectorAll('.pane'),p => Number(p.style.flexGrow))});
}
panes.onkeydown = e => {
  if (!e.target.matches('.separator') || !['ArrowLeft','ArrowRight'].includes(e.key)) return;
  e.preventDefault();
  sizePair(e.target,e.target.getBoundingClientRect().left+e.target.offsetWidth/2+(e.key==='ArrowLeft'?-16:16));
  saveSplit();
};
document.addEventListener('pointerdown',e => {
  if (e.button!==0 || !e.target.matches('#grip,.separator')) return;
  drag = e.target;
  drag.setPointerCapture(e.pointerId);
});
document.addEventListener('pointermove', e => {
  if (!drag) return;
  if (drag.id==='grip') {
    const w = document.body.classList.contains('right') ? innerWidth-e.clientX : e.clientX;
    document.body.style.setProperty('--width',clamp(w,200,420)+'px');
    layout();
  } else sizePair(drag,e.clientX);
});
document.addEventListener('lostpointercapture', () => {
  if (!drag) return;
  if (drag.id==='grip') send('setting',{path:['general','sidebarWidth'],value:parseFloat(document.body.style.getPropertyValue('--width'))});
  else saveSplit();
  drag=null;
});
let source;
nav.ondragstart = e => {
  source = e.target.closest('[data-tab]')?.dataset.tab;
  if (!source) return e.preventDefault();
  e.dataTransfer.effectAllowed='move';
  e.dataTransfer.setData('application/x-tuff-tab',source);
};
const spot = e => e.target.closest('[data-tab],[data-folder],[data-cmd=space],.favs,.rows');
const unmark = () => $('.drop')?.classList.remove('drop');
nav.ondragover = e => {
  const to = spot(e);
  unmark();
  if (!source || !to || to.dataset.tab===source) return;
  e.preventDefault();
  e.dataTransfer.dropEffect='move';
  to.classList.add('drop');
};
nav.ondragend = () => { source=null; unmark(); };
document.addEventListener('dragover',e => e.preventDefault());
document.addEventListener('drop', e => {
  e.preventDefault();
  const to = spot(e);
  if (source && to && to.dataset.tab!==source) {
    const {tab,folder,id}=to.dataset;
    const dest = tab ? {before:tab} : folder ? {folder} : id ? {space:id} : {section:to.matches('.favs')?'favorites':'tabs'};
    send('move',{id:source,...dest});
  }
  nav.ondragend();
});
let peekTimer, swipe = 0, swipeTimer;
function peek(value) {
  if (drag || overlay || !document.body.matches('.collapsed.peek,.hide-top')) return;
  peeking = value;
  document.body.classList.toggle('peeking',value);
  layout();
}
$('#edge').onpointerenter = () => { clearTimeout(peekTimer); peek(true); };
nav.onpointerenter = () => clearTimeout(peekTimer);
nav.onpointerleave = () => { if (peeking) peekTimer=setTimeout(() => peek(false),260); };
nav.onwheel = e => {
  const rail = e.target.closest('.bookmarks,.spaces,.horizontal .rows');
  if (rail && rail.scrollWidth>rail.clientWidth) {
    rail.scrollLeft += e.deltaY || e.deltaX;
    e.preventDefault();
  } else if (Math.abs(e.deltaX)>Math.abs(e.deltaY) && !state.horizontal && !state.private) {
    e.preventDefault();
    const before = swipe;
    swipe += e.deltaX;
    if (Math.abs(before)<80 && Math.abs(swipe)>=80) send(swipe>0?'nextSpace':'previousSpace');
    clearTimeout(swipeTimer);
    swipeTimer=setTimeout(() => swipe=0,160);
  }
};

document.addEventListener('keydown', e => {
  if (e.defaultPrevented || e.isComposing) return;
  if (e.key==='Escape') { e.preventDefault(); escape(); return; }
  if (overlay==='prompt' && e.key==='Enter') {
    e.preventDefault();
    if (document.activeElement.matches('[data-cmd=cancel]') && !e.ctrlKey) return answer(false);
    if (!promptInfo.info.destructive || e.ctrlKey) answer(true);
  } else if (overlay && e.key==='Tab') {
    const focusable = Array.from($('#'+overlay).querySelectorAll('button:enabled,input,select')).filter(el => el.offsetWidth>0);
    const i = focusable.indexOf(document.activeElement);
    e.preventDefault();
    focusable[(i + (e.shiftKey?-1:1) + focusable.length)%focusable.length]?.focus();
  } else if (!overlay && !e.target.matches('input') && !e.ctrlKey && !e.altKey && !e.metaKey &&
      e.key.length===1 && e.key!==' ' && $('.start')) {
    e.preventDefault();
    palette(state.selected ? 'openLocation' : 'newTab',e.key);
  }
});
let toastTimer;
web.addEventListener('message', ({data:m}) => {
  if (!m || (promptInfo && !['prompt','promptResult','type','escape','toast','layout'].includes(m.cmd))) return;
  switch (m.cmd) {
    case 'layout': lastLayout = null; layout(); break;
    case 'pageContext':
      pageContext = true;
      openMenu('pageContext', m.items, {x:m.x/devicePixelRatio, y:m.y/devicePixelRatio});
      break;
    case 'newTab': case 'openLocation': case 'split': palette(m.cmd); break;
    case 'type': {
      const field = document.activeElement;
      if (field.matches('input:not([type=checkbox])')) {
        field.value=m.text || '';
        field.dispatchEvent(new Event('input'));
      } else if (!overlay && !$('#find').hidden) {
        needle.focus();
        needle.value=m.text || '';
        find();
      } else if (!overlay) palette('newTab',m.text || '');
      break;
    }
    case 'suggestions':
      if (overlay==='palette' && m.query===typed) {
        remote = m.items || [];
        fillResults();
      }
      break;
    case 'menu': openMenu('menu',null,point($('[data-cmd=menu]'))); break;
    case 'find': if (overlay) dismiss(false); openFind(); break;
    case 'findNext': case 'findPrevious': if ($('#find').hidden) openFind(); else find(m.cmd==='findPrevious'); break;
    case 'findCount':
      if (!$('#find').hidden && m.text === needle.value) $('#count').textContent=m.total ? m.current+' / '+m.total : 'No matches';
      break;
    case 'escape': escape(); break;
    case 'rename': case 'newSpace': case 'newProfile': case 'newFolder': naming(m.cmd,m.id?{id:m.id}:{}); break;
    case 'prompt': prompt(m); break;
    case 'promptResult':
      if (promptInfo) {
        $('#fields').querySelectorAll('input,select').forEach((field,i) => {
          const value = m.values?.[i];
          if (value == null) return;
          if (field.type==='checkbox') field.checked=String(value)==='true';
          else field.value=value;
        });
        answer(!!m.accepted);
      }
      break;
    case 'welcome': welcome(0); break;
    case 'toast':
      clearTimeout(toastTimer);
      $('#toast').textContent=m.message;
      $('#toast').hidden=false;
      layout();
      toastTimer=setTimeout(() => {$('#toast').hidden=true;layout();},2400);
      break;
  }
});
send('ready');
})();
