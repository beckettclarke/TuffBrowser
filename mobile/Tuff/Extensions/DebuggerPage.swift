/// What runs in a page while an extension debugs it (`ExtensionDebugger`), in place of the DevTools protocol WebKit
/// keeps to itself: the handles scripts' values are known by, the document as the protocol tells of it, and input.
///
/// One object, `__tuffCDP`, in the page's own world, made the first time a command needs it: values an extension holds on
/// to and the page's own globals have to be in one place. Pages nobody debugs never see it.
enum DebuggerPage {
    static let handler = "tuffDebugger"

    /// Makes the object. `context` is a number the frame goes by; it keeps apart what different frames hand out.
    static let engine = """
    if (!window.__tuffCDP) {
      Object.defineProperty(window, '__tuffCDP', { value: (\(source))(1 + Math.floor(Math.random() * 8e6)), configurable: true });
    }

    """

    private static let source = #"""
    (context) => {
      const E = { context };
      /** Does something from a timer. Straight from a script of an app's, WebKit takes giving a field the keyboard for the user's
          doing: the phone's keyboard comes up, and the page moves from under the next click. */
      const timer = window.setTimeout.bind(window);
      /** Sent past its end when it's there already, a page goes on believing it went (`scrollY`, where everything is) though the
          view stayed: it's told where it is before anything's done by it. */
      const inBounds = () => {
        const root = document.scrollingElement, end = root ? Math.max(0, root.scrollHeight - innerHeight) : 0;
        if (root && window === window.top && scrollY > end + 1) scrollTo({ left: scrollX, top: end, behavior: 'instant' });
      };
      E.quietly = (work) => new Promise((done, failed) => timer(() => { try { inBounds(); done(work()); } catch (error) { failed(error); } }, 0));
      const objects = new Map(), nodes = new Map(), numbers = new WeakMap(), groups = new Map();
      let nextObject = 1, nextNode = context * 1000000 + 1;
      const fail = (message) => { throw new ProtocolError(message); };
      class ProtocolError extends Error {}
      E.ProtocolError = ProtocolError;

      // MARK: Values

      const hold = (value, group) => {
        const id = context + '.' + nextObject++;
        objects.set(id, value);
        if (group) { if (!groups.has(group)) groups.set(group, []); groups.get(group).push(id); }
        return id;
      };
      const held = (id) => objects.has(id) ? objects.get(id) : fail('Could not find object with given id');
      const tag = (value) => { try { return Object.prototype.toString.call(value).slice(8, -1); } catch (e) { return 'Object'; } };
      const isNode = (value) => { try { return typeof value.nodeType === 'number' && typeof value.nodeName === 'string'; } catch (e) { return false; } };
      const nodeText = (node) => node.nodeType === 1
        ? node.localName + (node.id ? '#' + node.id : '') + (typeof node.className === 'string' && node.className.trim() ? '.' + node.className.trim().split(/\s+/).join('.') : '')
        : node.nodeName;

      const plain = (value) => {
        const seen = new Set();
        const walk = (item, depth) => {
          if (item === null || typeof item === 'string' || typeof item === 'boolean') return item;
          if (typeof item === 'number') return Number.isFinite(item) ? item : null;
          if (typeof item !== 'object') return undefined;
          if (depth > 200 || seen.has(item)) fail('Object reference chain is too long');
          if (isNode(item) || item === window) return {};
          if (typeof item.toJSON === 'function') return walk(item.toJSON(), depth + 1);
          seen.add(item);
          let copy;
          if (Array.isArray(item)) copy = item.map((part) => { const made = walk(part, depth + 1); return made === undefined ? null : made; });
          else {
            copy = {};
            for (const key of Object.keys(item)) { const made = walk(item[key], depth + 1); if (made !== undefined) copy[key] = made; }
          }
          seen.delete(item);
          return copy;
        };
        return walk(value, 0);
      };

      /** A protocol RemoteObject. */
      const remote = (value, options = {}) => {
        const type = typeof value;
        if (type === 'undefined') return { type };
        if (type === 'string' || type === 'boolean') return { type, value };
        if (type === 'number') {
          if (Number.isFinite(value) && !Object.is(value, -0)) return { type, value, description: String(value) };
          const text = Object.is(value, -0) ? '-0' : String(value);
          return { type, unserializableValue: text, description: text };
        }
        if (type === 'bigint') return { type, unserializableValue: value + 'n', description: value + 'n' };
        if (value === null) return { type: 'object', subtype: 'null', value: null };
        if (options.returnByValue && type !== 'symbol') return { type, value: type === 'function' ? {} : plain(value) };
        const out = { type, objectId: hold(value, options.objectGroup) };
        if (type === 'symbol') return Object.assign(out, { description: String(value) });
        let name = '';
        try { name = value.constructor && value.constructor.name || ''; } catch (e) {}
        out.className = name || tag(value);
        if (type === 'function') { try { out.description = Function.prototype.toString.call(value); } catch (e) { out.description = 'function'; } return out; }
        const kind = tag(value);
        if (isNode(value)) { out.subtype = 'node'; out.description = nodeText(value); }
        else if (Array.isArray(value)) { out.subtype = 'array'; out.description = 'Array(' + value.length + ')'; }
        else if (value instanceof Error || kind === 'Error') { out.subtype = 'error'; out.description = errorText(value); }
        else {
          const subtypes = { Map: 'map', Set: 'set', WeakMap: 'weakmap', WeakSet: 'weakset', Date: 'date', RegExp: 'regexp', Promise: 'promise',
            ArrayBuffer: 'arraybuffer', DataView: 'dataview' };
          if (subtypes[kind]) out.subtype = subtypes[kind];
          else if (ArrayBuffer.isView(value)) out.subtype = 'typedarray';
          out.description = kind === 'Date' || kind === 'RegExp' ? String(value)
            : kind === 'Map' || kind === 'Set' ? kind + '(' + value.size + ')'
            : 'length' in value && typeof value.length === 'number' ? out.className + '(' + value.length + ')' : out.className;
        }
        return out;
      };
      /** Where an error came from. What Tuff itself runs is left out: as many of these as there are lines is what clients cut from the text. */
      const calls = (error) => (error && typeof error.stack === 'string' ? error.stack.split('\n') : []).filter((line) => line.trim() && !line.includes('user-script:')).slice(0, 12).map((line) => {
        const at = line.lastIndexOf('@'), place = /^(.*?):(\d+):(\d+)$/.exec(line.slice(at + 1));
        return { functionName: at > 0 ? line.slice(0, at) : '', scriptId: '0', url: place ? place[1] : '', lineNumber: place ? place[2] - 1 : 0, columnNumber: place ? place[3] - 1 : 0 };
      });
      const errorText = (error) => {
        const head = (error.name || 'Error') + (error.message ? ': ' + error.message : '');
        return [head, ...calls(error).map((call) => '    at ' + (call.functionName || '<anonymous>') + (call.url ? ' (' + call.url + ':' + (call.lineNumber + 1) + ':' + (call.columnNumber + 1) + ')' : ''))].join('\n');
      };
      const thrown = (error, options) => ({
        result: remote(error, Object.assign({}, options, { returnByValue: false })),
        exceptionDetails: { exceptionId: nextObject++, text: 'Uncaught', lineNumber: (error && error.line || 1) - 1, columnNumber: error && error.column || 0,
          executionContextId: context, stackTrace: { callFrames: calls(error) }, exception: remote(error, Object.assign({}, options, { returnByValue: false })) },
      });

      const answer = async (make, options) => {
        let value;
        try {
          value = make();
          // In a wrapper, or the function giving it would wait for a promise nobody wants waited for.
          if (options.awaitPromise) value = await value;
        } catch (error) {
          if (error instanceof ProtocolError) throw error;
          return thrown(error, options);
        }
        return { result: remote(value, options) };
      };
      const argument = (item) => {
        if (!item) return undefined;
        if (typeof item.objectId === 'string') return held(item.objectId);
        if (typeof item.unserializableValue === 'string') {
          const text = item.unserializableValue;
          return text.endsWith('n') && /^-?\d+n$/.test(text) ? BigInt(text.slice(0, -1)) : text === '-0' ? -0 : Number(text);
        }
        return item.value;
      };

      E.evaluate = (make, options) => answer(make, options);
      /** For what isn't one expression. Pages may forbid it (their CSP); then Tuff has WebKit run it. */
      E.script = async (source, options) => {
        try { if (window.eval('1') !== 1) return { blocked: true }; } catch (e) { return { blocked: true }; }
        return answer(() => window.eval(source), options);
      };
      E.call = (fn, options) => {
        const self = options.objectId ? held(options.objectId) : window, given = (options.arguments || []).map(argument);
        return answer(() => fn.apply(self, given), options);
      };
      E.awaitPromise = (options) => answer(() => held(options.promiseObjectId), Object.assign({}, options, { awaitPromise: true }));
      E.release = (id) => { objects.delete(id); return {}; };
      E.releaseGroup = (name) => { for (const id of groups.get(name) || []) objects.delete(id); groups.delete(name); return {}; };
      E.properties = ({ objectId, ownProperties, accessorPropertiesOnly, generatePreview }) => {
        const object = held(objectId), result = [], seen = new Set();
        for (let from = Object(object), own = true; from; from = Object.getPrototypeOf(from), own = false) {
          for (const key of Reflect.ownKeys(from)) {
            if (seen.has(key) || result.length >= 2000) continue;
            seen.add(key);
            const found = Object.getOwnPropertyDescriptor(from, key);
            if (!found || accessorPropertiesOnly && !found.get && !found.set) continue;
            const item = { name: String(key), configurable: !!found.configurable, enumerable: !!found.enumerable, isOwn: own };
            if (typeof key === 'symbol') item.symbol = remote(key);
            if (found.get || found.set) Object.assign(item, { get: remote(found.get), set: remote(found.set) });
            else Object.assign(item, { value: remote(found.value), writable: !!found.writable });
            result.push(item);
          }
          if (ownProperties) break;
        }
        return { result };
      };

      // MARK: The document

      const number = (node) => {
        let id = numbers.get(node);
        if (!id) { id = nextNode++; numbers.set(node, id); nodes.set(id, new WeakRef(node)); }
        return id;
      };
      const nodeAt = (id) => { const node = nodes.get(id) && nodes.get(id).deref(); return node || fail('Could not find node with given id'); };
      const nodeOf = (a) => {
        if (typeof a.nodeId === 'number' && a.nodeId) return nodeAt(a.nodeId);
        if (typeof a.backendNodeId === 'number') return nodeAt(a.backendNodeId);
        if (typeof a.objectId === 'string') { const node = held(a.objectId); return isNode(node) ? node : fail("Object id doesn't reference a Node"); }
        return fail('Either nodeId, backendNodeId or objectId must be specified');
      };
      const element = (a) => { const node = nodeOf(a); return node.nodeType === 1 ? node : node.parentElement || fail('Node is not an Element'); };
      const inner = (frame) => { try { return frame.contentDocument; } catch (e) { return null; } };
      const isFrame = (node) => node && (node.localName === 'iframe' || node.localName === 'frame');
      const frameIndex = (frame) => { for (let i = 0; i < frame.ownerDocument.defaultView.length; i++) if (frame.ownerDocument.defaultView[i] === frame.contentWindow) return i; return -1; };
      const describe = (node, depth, pierce) => {
        const id = number(node);
        const out = { nodeId: id, backendNodeId: id, nodeType: node.nodeType, nodeName: node.nodeName, localName: node.localName || '', nodeValue: node.nodeValue || '' };
        if (node.nodeType === 9) Object.assign(out, { documentURL: node.URL, baseURL: node.baseURI, xmlVersion: '', compatibilityMode: node.compatMode === 'CSS1Compat' ? 'NoQuirksMode' : 'QuirksMode' });
        if (node.nodeType === 10) Object.assign(out, { publicId: node.publicId, systemId: node.systemId });
        if (node.nodeType === 11 && node.host) out.shadowRootType = node.mode;
        if (node.parentNode) out.parentId = number(node.parentNode);
        if (node.nodeType === 1) {
          out.attributes = [...node.attributes].flatMap((item) => [item.name, item.value]);
          if (node.namespaceURI === 'http://www.w3.org/2000/svg') out.isSVG = true;
          if (isFrame(node)) {
            out.__frame = frameIndex(node);
            if (inner(node) && (pierce || depth === 0)) out.contentDocument = describe(inner(node), pierce ? next(depth) : 0, pierce);
          }
          if (node.shadowRoot) out.shadowRoots = [describe(node.shadowRoot, pierce ? next(depth) : 0, pierce)];
        }
        const children = [...(node.childNodes || [])].filter((child) => child.nodeType !== 3 || child.nodeValue.trim());
        if ([1, 9, 11].includes(node.nodeType)) out.childNodeCount = children.length;
        if (depth !== 0 && children.length) out.children = children.map((child) => describe(child, next(depth), pierce));
        return out;
      };
      const next = (depth) => depth < 0 ? -1 : Math.max(0, depth - 1);

      // Where a document inside this frame's page begins, in this frame's.
      const origin = (node) => {
        let x = 0, y = 0;
        for (let view = (node.ownerDocument || node).defaultView; view && view !== window && view.frameElement; view = view.parent) {
          const place = inside(view.frameElement);
          x += place.x; y += place.y;
        }
        return { x, y };
      };
      const inside = (frame) => {
        const box = frame.getBoundingClientRect(), style = frame.ownerDocument.defaultView.getComputedStyle(frame), size = (name) => parseFloat(style[name]) || 0;
        return { x: box.left + size('borderLeftWidth') + size('paddingLeft'), y: box.top + size('borderTopWidth') + size('paddingTop') };
      };
      const quad = (l, t, r, b) => [l, t, r, t, r, b, l, b];

      const D = {
        getDocument: (a) => ({ root: describe(document, a.depth === undefined ? 2 : a.depth, !!a.pierce) }),
        getFlattenedDocument: (a) => {
          const list = [];
          const walk = (node) => { list.push(node); for (const child of [...(node.children || []), ...(node.shadowRoots || []), ...(node.contentDocument ? [node.contentDocument] : [])]) walk(child); delete node.children; };
          walk(describe(document, a.depth === undefined ? -1 : a.depth, !!a.pierce));
          return { nodes: list };
        },
        describeNode: (a) => ({ node: describe(nodeOf(a), a.depth === undefined ? 1 : a.depth, !!a.pierce) }),
        requestChildNodes: () => ({}),
        querySelector: (a) => { const found = nodeAt(a.nodeId).querySelector(a.selector); return { nodeId: found ? number(found) : 0 }; },
        querySelectorAll: (a) => ({ nodeIds: [...nodeAt(a.nodeId).querySelectorAll(a.selector)].map(number) }),
        pushNodesByBackendIdsToFrontend: (a) => ({ nodeIds: a.backendNodeIds || [] }),
        performSearch: (a) => {
          let found = [];
          try { found = [...document.querySelectorAll(a.query)]; } catch (e) {}
          if (!found.length) {
            try { const all = document.evaluate(a.query, document, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null); for (let i = 0; i < all.snapshotLength; i++) found.push(all.snapshotItem(i)); } catch (e) {}
          }
          if (!found.length) {
            const words = document.createTreeWalker(document, NodeFilter.SHOW_TEXT), wanted = String(a.query).toLowerCase();
            while (words.nextNode()) if (words.currentNode.nodeValue.toLowerCase().includes(wanted)) found.push(words.currentNode);
          }
          return { searchId: hold(found), resultCount: found.length };
        },
        getSearchResults: (a) => ({ nodeIds: held(a.searchId).slice(a.fromIndex || 0, a.toIndex).map(number) }),
        discardSearchResults: (a) => E.release(a.searchId),
        getOuterHTML: (a) => { const node = nodeOf(a); return { outerHTML: node.nodeType === 9 ? node.documentElement.outerHTML : node.outerHTML !== undefined ? node.outerHTML : node.innerHTML !== undefined ? node.innerHTML : node.nodeValue || '' }; },
        setOuterHTML: (a) => { element(a).outerHTML = a.outerHTML; return {}; },
        getAttributes: (a) => ({ attributes: [...element(a).attributes].flatMap((item) => [item.name, item.value]) }),
        setAttributeValue: (a) => { element(a).setAttribute(a.name, a.value); return {}; },
        setAttributesAsText: (a) => {
          const holder = document.createElement('template');
          holder.innerHTML = '<i ' + a.text + '></i>';
          const node = element(a);
          if (a.name) node.removeAttribute(a.name);
          for (const item of holder.content.firstElementChild.attributes) node.setAttribute(item.name, item.value);
          return {};
        },
        removeAttribute: (a) => { element(a).removeAttribute(a.name); return {}; },
        setNodeValue: (a) => { nodeOf(a).nodeValue = a.value; return {}; },
        removeNode: (a) => { nodeOf(a).remove(); return {}; },
        getBoxModel: (a) => {
          const node = element(a), box = node.getBoundingClientRect(), style = getComputedStyle(node), from = origin(node);
          if (!node.getClientRects().length) fail('Could not compute box model.');
          const px = (name) => parseFloat(style[name]) || 0;
          const sides = (kind, suffix = '') => ['Left', 'Top', 'Right', 'Bottom'].map((side) => px(kind + side + suffix));
          const border = [box.left + from.x, box.top + from.y, box.right + from.x, box.bottom + from.y];
          const inset = (r, s, sign = 1) => [r[0] + s[0] * sign, r[1] + s[1] * sign, r[2] - s[2] * sign, r[3] - s[3] * sign];
          const padding = inset(border, sides('border', 'Width')), content = inset(padding, sides('padding')), margin = inset(border, sides('margin'), -1);
          return { model: { content: quad(...content), padding: quad(...padding), border: quad(...border), margin: quad(...margin), width: Math.round(box.width), height: Math.round(box.height) } };
        },
        getContentQuads: (a) => {
          const node = nodeOf(a), from = origin(node);
          const range = document.createRange();
          if (node.nodeType !== 1) range.selectNode(node);
          const quads = [...(node.nodeType === 1 ? node : range).getClientRects()].filter((r) => r.width && r.height).map((r) => quad(r.left + from.x, r.top + from.y, r.right + from.x, r.bottom + from.y));
          return { quads };
        },
        scrollIntoViewIfNeeded: (a) => {
          const node = element(a), box = node.getBoundingClientRect();
          if (!node.isConnected) fail('Node is detached from document');
          if (box.top < 0 || box.left < 0 || box.bottom > innerHeight || box.right > innerWidth || origin(node).y) node.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          return {};
        },
        focus: (a) => { const node = element(a); if (!focusable(node)) fail('Element is not focusable'); focus(node); return {}; },
        resolveNode: (a) => ({ object: remote(nodeOf(a), { objectGroup: a.objectGroup }) }),
        requestNode: (a) => ({ nodeId: number(nodeOf(a)) }),
        // The place is one on the whole page, not in what's showing of it.
        getNodeForLocation: (a) => {
          const { node, into, x, y } = hit(a.x - (a.inside ? 0 : scrollX), a.y - (a.inside ? 0 : scrollY));
          if (into !== undefined) return { into, x, y, inside: true };
          if (!node) fail('No node found at given location');
          return { backendNodeId: number(node), nodeId: number(node) };
        },
        // Tuff's own: the element a frame inside this one is in.
        frameOwner: (a) => {
          const frame = [...allFrames(document)].find((item) => item.contentWindow === window[a.index]);
          if (!frame) fail('Frame with the given id was not found.');
          return Object.assign({ backendNodeId: number(frame), nodeId: number(frame), name: frame.name || '' }, inside(frame));
        },
        getComputedStyleForNode: (a) => { const style = getComputedStyle(element(a)); return { computedStyle: [...style].map((name) => ({ name, value: style.getPropertyValue(name) })) }; },
        getInlineStylesForNode: (a) => ({ inlineStyle: styles(element(a).style) }),
        getMatchedStylesForNode: (a) => {
          const node = element(a), matchedCSSRules = [];
          const walk = (rules) => {
            for (const rule of rules) {
              if (rule.selectorText) {
                try { if (!node.matches(rule.selectorText)) continue; } catch (e) { continue; }
                matchedCSSRules.push({ matchingSelectors: [0], rule: { origin: 'regular', style: styles(rule.style), selectorList: { text: rule.selectorText, selectors: rule.selectorText.split(',').map((text) => ({ text: text.trim() })) } } });
              } else if (rule.cssRules && (!rule.media || matchMedia(rule.media.mediaText).matches)) walk(rule.cssRules);
            }
          };
          for (const sheet of document.styleSheets) { try { walk(sheet.cssRules); } catch (e) {} }
          return { inlineStyle: styles(node.style), matchedCSSRules };
        },
      };
      const styles = (style) => ({ cssText: style ? style.cssText : '', shorthandEntries: [], cssProperties: [...(style || [])].map((name) => ({ name, value: style.getPropertyValue(name), important: style.getPropertyPriority(name) === 'important' })) });
      const allFrames = function* (root) {
        for (const frame of root.querySelectorAll('iframe, frame')) yield frame;
        for (const host of root.querySelectorAll('*')) if (host.shadowRoot) yield* allFrames(host.shadowRoot);
      };
      E.dom = (action, args) => (D[action] || (() => fail('Unknown action')))(args);

      // MARK: Accessibility

      const roles = { a: (n) => n.hasAttribute('href') ? 'link' : 'generic', button: 'button', select: (n) => n.multiple || n.size > 1 ? 'listbox' : 'combobox', option: 'option', textarea: 'textbox',
        img: (n) => n.getAttribute('alt') === '' ? 'none' : 'image', svg: 'image', h1: 'heading', h2: 'heading', h3: 'heading', h4: 'heading', h5: 'heading', h6: 'heading',
        nav: 'navigation', main: 'main', header: 'banner', footer: 'contentinfo', aside: 'complementary', form: 'form', section: (n) => n.hasAttribute('aria-label') || n.hasAttribute('aria-labelledby') ? 'region' : 'generic',
        article: 'article', ul: 'list', ol: 'list', li: 'listitem', dl: 'DescriptionList', dt: 'DescriptionListTerm', dd: 'DescriptionListDetail', table: 'table', tr: 'row', td: 'cell', th: 'columnheader', thead: 'rowgroup', tbody: 'rowgroup',
        p: 'paragraph', label: 'LabelText', dialog: 'dialog', iframe: 'Iframe', details: 'Details', summary: 'DisclosureTriangle', hr: 'separator', progress: 'progressbar', meter: 'meter', output: 'status', fieldset: 'group', figure: 'figure',
        figcaption: 'Figcaption', video: 'Video', audio: 'Audio', canvas: 'Canvas', blockquote: 'blockquote', code: 'code', em: 'emphasis', strong: 'strong', search: 'search', time: 'time', menu: 'list', pre: 'generic' };
      const inputRoles = { button: 'button', submit: 'button', reset: 'button', image: 'button', checkbox: 'checkbox', radio: 'radio', range: 'slider', number: 'spinbutton', search: 'searchbox', color: 'ColorWell', date: 'Date', time: 'InputTime', file: 'button' };
      const role = (node) => {
        const given = (node.getAttribute('role') || '').trim().split(/\s+/)[0];
        if (given) return given === 'presentation' ? 'none' : given === 'img' ? 'image' : given;
        if (node.localName === 'input') return node.list ? 'combobox' : inputRoles[node.type] || 'textbox';
        const found = roles[node.localName];
        return typeof found === 'function' ? found(node) : found || 'generic';
      };
      const named = new Set(['link', 'button', 'heading', 'option', 'checkbox', 'radio', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'switch', 'cell', 'columnheader', 'rowheader', 'gridcell', 'treeitem', 'tooltip', 'DisclosureTriangle', 'LabelText', 'row']);
      const tidy = (text) => String(text || '').replace(/\s+/g, ' ').trim();
      const spoken = (node) => {
        const parts = [];
        const walk = (item) => {
          for (const child of item.childNodes) {
            if (child.nodeType === 3) parts.push(child.nodeValue);
            else if (child.nodeType === 1 && !hidden(child)) {
              const own = child.getAttribute('aria-label') || (child.localName === 'img' ? child.alt : '');
              if (own) parts.push(' ' + own + ' '); else { parts.push(' '); walk(child); parts.push(' '); }
            }
          }
        };
        walk(node.shadowRoot || node);
        return tidy(parts.join('')).slice(0, 2000);
      };
      const hidden = (node) => {
        if (node.getAttribute('aria-hidden') === 'true' || ['script', 'style', 'template', 'noscript', 'head', 'meta', 'link', 'title'].includes(node.localName)) return true;
        return node.checkVisibility ? !node.checkVisibility({ visibilityProperty: true }) && getComputedStyle(node).display !== 'contents' : getComputedStyle(node).display === 'none';
      };
      const nameOf = (node, kind) => {
        const by = tidy((node.getAttribute('aria-labelledby') || '').split(/\s+/).filter(Boolean).map((id) => { const found = node.getRootNode().getElementById && node.getRootNode().getElementById(id); return found ? tidy(found.textContent) : ''; }).join(' '));
        if (by) return by;
        const own = tidy(node.getAttribute('aria-label'));
        if (own) return own;
        if (node.labels && node.labels.length) { const text = tidy([...node.labels].map((label) => label.textContent).join(' ')); if (text) return text; }
        if (node.localName === 'input' && ['submit', 'button', 'reset'].includes(node.type)) return node.value || (node.type === 'submit' ? 'Submit' : node.type === 'reset' ? 'Reset' : '');
        if (node.alt) return tidy(node.alt);
        if (named.has(kind)) { const text = spoken(node); if (text) return text; }
        if (node.localName === 'svg') { const title = node.querySelector('title'); if (title) return tidy(title.textContent); }
        return tidy(node.getAttribute('title') || node.getAttribute('placeholder') || node.getAttribute('aria-placeholder'));
      };
      const held2 = (type, value) => ({ type, value });
      const described = (node, focused) => {
        const kind = role(node), properties = [], add = (name, type, value) => properties.push({ name, value: held2(type, value) });
        const flag = (name) => node.getAttribute('aria-' + name);
        if (node.matches(':disabled') || flag('disabled') === 'true') add('disabled', 'boolean', true);
        if (focusable(node)) add('focusable', 'booleanOrUndefined', true);
        if (focused === node) add('focused', 'booleanOrUndefined', true);
        if (/^h[1-6]$/.test(node.localName) || flag('level')) add('level', 'integer', Number(flag('level') || node.localName[1]));
        if (['checkbox', 'radio', 'switch', 'menuitemcheckbox', 'menuitemradio'].includes(kind)) add('checked', 'tristate', node.indeterminate ? 'mixed' : String(node.checked !== undefined ? node.checked : flag('checked') === 'true'));
        if (flag('expanded')) add('expanded', 'booleanOrUndefined', flag('expanded') === 'true');
        if (flag('pressed')) add('pressed', 'tristate', flag('pressed'));
        if (flag('selected') || node.localName === 'option') add('selected', 'booleanOrUndefined', node.localName === 'option' ? node.selected : flag('selected') === 'true');
        if (flag('haspopup')) add('hasPopup', 'token', flag('haspopup'));
        if (node.required || flag('required') === 'true') add('required', 'boolean', true);
        if (node.readOnly) add('readonly', 'boolean', true);
        if (kind === 'link' && node.href) add('url', 'string', String(node.href.baseVal || node.href));
        if (editable(node)) add('editable', 'token', node.isContentEditable ? 'richtext' : 'plaintext');
        const out = { role: held2('role', kind), name: Object.assign(held2('computedString', nameOf(node, kind)), { sources: [] }), properties };
        delete out.name.sources;
        if (node.localName === 'select') out.value = held2('string', node.selectedOptions[0] ? tidy(node.selectedOptions[0].label) : '');
        else if ('value' in node && ['input', 'textarea', 'progress', 'meter'].includes(node.localName) && !['checkbox', 'radio', 'submit', 'button', 'file'].includes(node.type)) {
          out.value = held2('string', node.type === 'password' ? '•'.repeat(node.value.length) : String(node.value));
        }
        const about = tidy((node.getAttribute('aria-describedby') || '').split(/\s+/).filter(Boolean).map((id) => (document.getElementById(id) || {}).textContent || '').join(' '));
        if (about) out.description = held2('computedString', about);
        return out;
      };
      E.accessibility = ({ root, depth, ancestors, accessibleName, role: wanted }) => {
        const list = [], focused = active(), top = root || document;
        const visit = (node, parent, level) => {
          const id = String(number(node));
          if (node.nodeType === 3) {
            const text = tidy(node.nodeValue);
            if (!text) return [];
            list.push({ nodeId: id, ignored: false, role: held2('internalRole', 'StaticText'), name: held2('computedString', text), properties: [], childIds: [], parentId: parent, backendDOMNodeId: Number(id) });
            return [id];
          }
          if (node.nodeType === 1 && hidden(node)) return [];
          const isDocument = node.nodeType === 9;
          const about = isDocument ? { role: held2('internalRole', 'RootWebArea'), name: held2('computedString', node.title), properties: [{ name: 'focusable', value: held2('booleanOrUndefined', true) }, { name: 'url', value: held2('string', node.URL) }] } : described(node, focused);
          // As browsers do, elements that say nothing are left out and their children take their place.
          const dull = !isDocument && ['generic', 'none'].includes(about.role.value) && !about.name.value && !about.properties.length;
          const under = dull ? parent : id, item = dull ? null : Object.assign({ nodeId: id, ignored: false }, about, { childIds: [], backendDOMNodeId: Number(id) }, parent ? { parentId: parent } : {});
          if (item) list.push(item);
          const childIds = [];
          if (depth === undefined || level < depth || dull) {
            const slotted = node.localName === 'slot' ? node.assignedNodes() : [];
            const children = isFrame(node) && inner(node) ? [inner(node)] : slotted.length ? slotted : (node.shadowRoot || node).childNodes;
            if (!(node.localName === 'textarea' || node.localName === 'svg')) for (const child of children) if ([1, 3, 9].includes(child.nodeType)) childIds.push(...visit(child, under, dull ? level : level + 1));
          }
          if (!item) return childIds;
          item.childIds = childIds;
          return [id];
        };
        visit(top, undefined, 0);
        if (accessibleName === undefined && wanted === undefined) return { nodes: list };
        return { nodes: list.filter((item) => (accessibleName === undefined || item.name.value === accessibleName) && (wanted === undefined || item.role.value === wanted)) };
      };
      E.accessibilityOf = (args) => {
        const a = args || {}, given = a.nodeId || a.backendNodeId || a.objectId;
        return E.accessibility({ root: given ? nodeOf(a) : undefined, depth: a.depth, accessibleName: a.accessibleName, role: a.role });
      };

      // MARK: Input
      //
      // WebKit lets no app make touches or key presses, so these are events of the page's own making, with what a browser
      // does about them (focus, typing, following a link, scrolling) done here too, unless the page prevents it.

      /** What's at a point, through frames whose documents can be reached; `into` is one whose can't. */
      const hit = (x, y, root = document) => {
        let node = root.elementFromPoint(x, y);
        while (node && node.shadowRoot) {
          const deeper = node.shadowRoot.elementFromPoint(x, y);
          if (!deeper || deeper === node) break;
          node = deeper;
        }
        if (isFrame(node)) {
          const place = inside(node), document = inner(node);
          if (!document) return { into: frameIndex(node), x: x - place.x, y: y - place.y, node };
          if (document.documentElement) return hit(x - place.x, y - place.y, document);
        }
        return { node: node || root.documentElement, x, y };
      };
      const view = (node) => (node.ownerDocument || node).defaultView || window;
      /** What has the keyboard, in shadow trees and reachable frames too. */
      const active = () => {
        let node = document.activeElement;
        for (;;) {
          if (node && node.shadowRoot && node.shadowRoot.activeElement) node = node.shadowRoot.activeElement;
          else if (isFrame(node) && inner(node) && inner(node).activeElement) node = inner(node).activeElement;
          else return node || document.body || document.documentElement;
        }
      };
      E.activeFrame = () => { const node = active(); return isFrame(node) && !inner(node) ? frameIndex(node) : null; };
      const editableTypes = new Set(['text', 'search', 'url', 'tel', 'email', 'password', 'number', 'date', 'time', 'datetime-local', 'month', 'week']);
      const editable = (node) => !!node && (node.isContentEditable || node.localName === 'textarea' || node.localName === 'input' && editableTypes.has(node.type)) && !node.readOnly && !node.disabled;
      const isField = (node) => node.localName === 'input' || node.localName === 'textarea';
      const focusable = (node) => {
        if (!node || node.nodeType !== 1 || node.matches(':disabled')) return false;
        if (node.hasAttribute('tabindex') || node.isContentEditable) return true;
        return ['input', 'select', 'textarea', 'button', 'iframe', 'summary'].includes(node.localName) || ['a', 'area'].includes(node.localName) && node.hasAttribute('href') || ['audio', 'video'].includes(node.localName) && node.controls;
      };
      const parentOf = (node) => node.assignedSlot || node.parentElement || (node.getRootNode() instanceof view(node).ShadowRoot ? node.getRootNode().host : null);

      let typedInto = null;
      const told = (event) => { if (typedInto && typedInto.node === event.currentTarget) typedInto.value = typedInto.node.value; };
      /** WebKit tells a page nothing of focus while its view hasn't the app's own: what's missing is told here. */
      const focus = (node) => {
        const before = active();
        if (before === node) return;
        const heard = new Set(), names = ['focus', 'focusin', 'blur', 'focusout'], note = (event) => { if (event.isTrusted) heard.add(event.type); };
        const windows = new Set([node ? view(node) : window, view(before)]);
        for (const each of windows) for (const name of names) each.addEventListener(name, note, true);
        const changed = typedInto && typedInto.node === before && before.value !== typedInto.value;
        let sawChange = false;
        const noteChange = () => { sawChange = true; };
        before.addEventListener('change', noteChange);
        if (node) node.focus({ preventScroll: true }); else before.blur && before.blur();
        before.removeEventListener('change', noteChange);
        for (const each of windows) for (const name of names) each.removeEventListener(name, note, true);
        const tell = (target, name, other, bubbles) => { if (target && target.nodeType === 1 && !heard.has(name)) target.dispatchEvent(new (view(target).FocusEvent)(name, { bubbles, composed: true, relatedTarget: other && view(other) === view(target) ? other : null, view: view(target) })); };
        const real = before !== document.body && before !== document.documentElement;
        if (changed && !sawChange) before.dispatchEvent(new (view(before).Event)('change', { bubbles: true }));
        if (real) { tell(before, 'blur', node, false); tell(before, 'focusout', node, true); }
        if (node) { tell(node, 'focus', before, false); tell(node, 'focusin', before, true); }
        typedInto = node && 'value' in node ? { node, value: node.value } : null;
        if (typedInto) node.addEventListener('change', told);
      };
      const focusFrom = (node) => {
        let target = node;
        while (target && !focusable(target)) target = target.localName === 'label' ? null : parentOf(target);
        if (target && target.isContentEditable) while (target.parentElement && target.parentElement.isContentEditable) target = target.parentElement;
        if (target) focus(target); else if (node && !(node.closest && node.closest('label'))) focus(null);
      };

      const keysHeld = (bits = 0) => ({ altKey: !!(bits & 1), ctrlKey: !!(bits & 2), metaKey: !!(bits & 4), shiftKey: !!(bits & 8) });
      const buttonNumber = { left: 0, middle: 1, right: 2, back: 3, forward: 4 }, buttonBit = { left: 1, right: 2, middle: 4, back: 8, forward: 16 };
      let over = null, down = null, last = { x: 0, y: 0 }, dragging = null, sliding = null;

      const fire = (target, name, at, a, more = {}) => {
        const w = view(target), pointer = name.startsWith('pointer'), type = pointer ? w.PointerEvent : ['wheel'].includes(name) ? w.WheelEvent : w.MouseEvent;
        const quiet = /enter$|leave$/.test(name);
        const event = new type(name, Object.assign({
          bubbles: !quiet, cancelable: !quiet, composed: true, view: w, detail: 0, clientX: at.x, clientY: at.y, screenX: at.x, screenY: at.y,
          movementX: Math.round(at.x - last.x), movementY: Math.round(at.y - last.y), button: 0, buttons: a.buttons || 0,
        }, keysHeld(a.modifiers), pointer ? { pointerId: 1, isPrimary: true, pointerType: a.pointerType || 'mouse', width: 1, height: 1, pressure: a.buttons ? 0.5 : 0 } : {}, more));
        return target.dispatchEvent(event);
      };
      // A pointer that isn't there can't be captured: WebKit throws, in the middle of what the page does as it's pressed (sliders,
      // drawing apps). So capturing it is done here: what has it hears of it wherever it goes, until it's let go of.
      let pressing = false, captured = null, capturedTold = false;
      const lent = new WeakSet();
      const lendCapture = (w) => {
        if (lent.has(w)) return;
        lent.add(w);
        const kind = w.Element.prototype, { setPointerCapture: set, releasePointerCapture: release, hasPointerCapture: has } = kind;
        if (!set) return;
        const put = (name, value) => Object.defineProperty(kind, name, { value, writable: true, configurable: true, enumerable: true });
        put('setPointerCapture', { setPointerCapture(id) { if (id !== 1 || !pressing) return set.call(this, id); if (captured !== this) { letGo(); captured = this; } } }.setPointerCapture);
        put('releasePointerCapture', { releasePointerCapture(id) { if (id !== 1 || !pressing) return release.call(this, id); if (captured === this) letGo(); } }.releasePointerCapture);
        put('hasPointerCapture', { hasPointerCapture(id) { return id === 1 && pressing ? captured === this : has.call(this, id); } }.hasPointerCapture);
      };
      const tellCapture = (node, name) => node.dispatchEvent(new (view(node).PointerEvent)(name, { bubbles: true, composed: true, view: view(node), pointerId: 1, isPrimary: true, pointerType: 'mouse' }));
      const letGo = () => { const node = captured, told = capturedTold; captured = null; capturedTold = false; if (node && told) tellCapture(node, 'lostpointercapture'); };
      /** Who hears of the pointer at a node: what captured it, if anything did. */
      const hearer = (node) => {
        if (captured && !captured.isConnected) letGo();
        if (!captured || view(captured) !== view(node)) return node;
        if (!capturedTold) { capturedTold = true; tellCapture(captured, 'gotpointercapture'); }
        return captured || node;
      };
      const line = (node) => { const all = []; for (let item = node; item; item = parentOf(item)) all.push(item); return all; };
      const moveOver = (node, at, a) => {
        if (over === node) return;
        const from = over && over.isConnected ? over : null, before = from ? line(from) : [], after = line(node);
        over = node;
        for (const kind of ['pointer', 'mouse']) {
          if (from) { fire(from, kind + 'out', at, a, { relatedTarget: node }); for (const item of before) if (!after.includes(item)) fire(item, kind + 'leave', at, a, { relatedTarget: node }); }
          fire(node, kind + 'over', at, a, { relatedTarget: from });
          for (const item of [...after].reverse()) if (!before.includes(item)) fire(item, kind + 'enter', at, a, { relatedTarget: from });
        }
      };
      const caretAt = (node, x, y) => {
        const document = node.ownerDocument;
        if (document.caretRangeFromPoint) return document.caretRangeFromPoint(x, y);
        const found = document.caretPositionFromPoint && document.caretPositionFromPoint(x, y);
        if (!found) return null;
        const range = document.createRange();
        range.setStart(found.offsetNode, found.offset);
        return range;
      };
      const select = (node, at, count, extend) => {
        const selection = view(node).getSelection(), field = isField(node) ? node : null;
        if (field) {
          if (!editableTypes.has(field.type) && field.localName !== 'textarea') return;
          if (count >= 3 || count === 2 && !/\s/.test(field.value)) { field.select(); return; }
          if (active() !== field) return;
          // Where in a field a point is can't be asked; the end is where people type on.
          try { if (count === 2) field.select(); else if (!extend) field.setSelectionRange(field.value.length, field.value.length); } catch (e) {}
          return;
        }
        const range = caretAt(node, at.x, at.y);
        if (!range || !selection || view(node).getComputedStyle(node).webkitUserSelect === 'none') return;
        if (extend && selection.rangeCount) { selection.extend(range.startContainer, range.startOffset); return; }
        selection.removeAllRanges();
        selection.addRange(range);
        if (count === 2) { selection.modify('move', 'backward', 'word'); selection.modify('extend', 'forward', 'word'); }
        if (count >= 3) {
          let block = node;
          while (block.parentElement && view(block).getComputedStyle(block).display.startsWith('inline')) block = block.parentElement;
          selection.selectAllChildren(block);
        }
      };
      const setNative = (node, value) => {
        const w = view(node), kind = { textarea: w.HTMLTextAreaElement, select: w.HTMLSelectElement }[node.localName] || w.HTMLInputElement;
        // The page's framework may be watching the element's own `value`.
        Object.getOwnPropertyDescriptor(kind.prototype, 'value').set.call(node, value);
      };
      const slide = (node, x) => {
        const box = node.getBoundingClientRect(), low = Number(node.min || 0), high = Number(node.max || 100), step = node.step === 'any' ? 0 : Number(node.step || 1);
        let share = Math.min(1, Math.max(0, (x - box.left) / (box.width || 1)));
        if (view(node).getComputedStyle(node).direction === 'rtl') share = 1 - share;
        let value = low + share * (high - low);
        if (step) value = low + Math.round((value - low) / step) * step;
        const before = node.value;
        setNative(node, String(Number(value.toFixed(6))));
        if (node.value !== before) node.dispatchEvent(new (view(node).Event)('input', { bubbles: true }));
      };
      const drag = (name, target, at, a) => {
        const event = new (view(target).DragEvent)(name, Object.assign({ bubbles: true, cancelable: !['dragleave', 'dragend'].includes(name), composed: true, view: view(target), clientX: at.x, clientY: at.y, dataTransfer: dragging.data }, keysHeld(a.modifiers)));
        return !target.dispatchEvent(event);
      };
      const disabled = (node) => !!(node.closest && node.closest(':disabled'));

      E.mouse = (a) => {
        const found = hit(a.x, a.y);
        // A button let go of elsewhere than it was pressed still ends there.
        if (found.into !== undefined) {
          // A frame of another site's gets the keyboard from the page around it.
          if (a.type === 'mousePressed' && document.activeElement !== found.node) focus(found.node);
          return { into: found.into, x: found.x, y: found.y };
        }
        const node = found.node, at = { x: found.x, y: found.y }, name = a.button || 'none';
        const button = buttonNumber[name] === undefined ? 0 : buttonNumber[name], count = a.clickCount || 1;
        if (!node) return {};
        if (a.type === 'mouseWheel') return wheel(node, at, a);
        if (a.type === 'mouseMoved') {
          const w = view(node);
          moveOver(hearer(node), at, a);
          fire(hearer(node), 'pointermove', at, a, { button: -1 });
          fire(hearer(node), 'mousemove', at, a);
          if (down && down.button === 0 && (a.buttons || a.button === 'left')) {
            if (sliding) slide(sliding, at.x);
            else if (dragging) {
              if (dragging.over !== node) { if (dragging.over) drag('dragleave', dragging.over, at, a); dragging.over = node; dragging.takes = drag('dragenter', node, at, a); }
              dragging.takes = drag('dragover', node, at, a);
            } else if (Math.hypot(at.x - down.x, at.y - down.y) > 3) {
              const source = line(down.node).find((item) => item.draggable && item.localName !== 'a' && item.localName !== 'img' || item.getAttribute && item.getAttribute('draggable') === 'true');
              if (source && w.DragEvent && w.DataTransfer) {
                dragging = { source, data: new w.DataTransfer(), over: null, takes: false };
                if (drag('dragstart', source, down, a)) dragging = null;
              } else if (!down.prevented && !source) {
                // Selecting text.
                select(node, at, 1, true);
              }
            }
          }
          last = at;
          return {};
        }
        if (a.type === 'mousePressed') {
          moveOver(node, at, a);
          const held = Object.assign({}, a, { buttons: a.buttons || buttonBit[name] || 1 });
          down = { node, button, x: at.x, y: at.y, prevented: false, chain: line(node) };
          lendCapture(view(node));
          pressing = true;
          const pointer = fire(node, 'pointerdown', at, held, { button });
          const allowed = disabled(node) ? true : pointer ? fire(hearer(node), 'mousedown', at, held, { button, detail: count }) : true;
          down.prevented = !allowed;
          if (allowed && node.isConnected) {
            const range = node.closest && node.closest('input[type=range]');
            focusFrom(node);
            if (button === 0 && range && !range.disabled) { sliding = range; slide(range, at.x); }
            else if (button === 0) select(node, at, count, !!(a.modifiers & 8));
          }
          if (button === 2) fire(node, 'contextmenu', at, held, { button });
          last = at;
          return {};
        }
        if (a.type === 'mouseReleased') {
          const pressed = down, node = hearer(found.node);
          const after = Object.assign({}, a, { buttons: 0 });
          down = null;
          if (dragging) {
            const { source, takes } = dragging, target = dragging.over;
            if (target && takes) drag('drop', node, at, a); else if (target) drag('dragleave', target, at, a);
            drag('dragend', source, at, a);
            dragging = null;
            letGo();
            pressing = false;
            last = at;
            return {};
          }
          fire(node, 'pointerup', at, after, { button });
          if (!disabled(node)) fire(node, 'mouseup', at, after, { button, detail: count });
          letGo();
          pressing = false;
          if (sliding) { const slid = sliding; sliding = null; slid.dispatchEvent(new (view(slid).Event)('change', { bubbles: true })); }
          last = at;
          if (!pressed || pressed.button !== button) return {};
          const chain = line(node), target = node === pressed.node ? node : pressed.chain.find((item) => chain.includes(item));
          if (target && target.isConnected && !disabled(target)) {
            if (button === 0) {
              fire(target, 'click', at, after, { button, detail: count, pointerId: 1, pointerType: a.pointerType || 'mouse' });
              if (count === 2) fire(target, 'dblclick', at, after, { button, detail: count });
            } else fire(target, 'auxclick', at, after, { button, detail: count });
          }
          return {};
        }
        return fail('type: unknown mouse event type ' + a.type);
      };

      const canScroll = (node, dx, dy) => {
        const w = view(node), root = node.ownerDocument.scrollingElement;
        const style = w.getComputedStyle(node), may = (value) => node === root ? value !== 'hidden' && value !== 'clip' : /auto|scroll|overlay/.test(value);
        const room = (now, whole, shown, by) => by > 0 ? Math.ceil(now + shown) < whole : by < 0 ? now > 0 : false;
        return may(style.overflowY) && room(node.scrollTop, node.scrollHeight, node.clientHeight, dy) || may(style.overflowX) && room(Math.abs(node.scrollLeft), node.scrollWidth, node.clientWidth, dx);
      };
      const scroll = (node, dx, dy) => {
        for (let item = node; item; item = parentOf(item) || (view(item) !== window && view(item).frameElement) || null) {
          if (item.nodeType === 1 && canScroll(item, dx, dy)) { item.scrollBy({ left: dx, top: dy, behavior: 'instant' }); return true; }
        }
        return false;
      };
      const wheel = (node, at, a) => {
        let dx = a.deltaX || 0, dy = a.deltaY || 0;
        moveOver(node, at, a);
        if (!fire(node, 'wheel', at, a, { deltaX: dx, deltaY: dy, deltaMode: 0 })) return {};
        if (a.modifiers & 8 && !dx) { dx = dy; dy = 0; }
        scroll(node, dx, dy);
        return {};
      };

      // Touches, for pages that listen to them: as after a real tap, a mouse's events and the click follow.
      let touched = null;
      E.touch = (a) => {
        const points = a.touchPoints || [], first = points[0] || touched && touched.last;
        if (!first) return {};
        const found = touched && a.type !== 'touchStart' ? touched : hit(first.x, first.y);
        if (found.into !== undefined) return { into: found.into, dx: first.x - found.x, dy: first.y - found.y };
        const node = found.node, w = view(node), shift = found.shift || { x: first.x - found.x, y: first.y - found.y };
        const at = { x: first.x - shift.x, y: first.y - shift.y }, name = { touchStart: 'touchstart', touchMove: 'touchmove', touchEnd: 'touchend', touchCancel: 'touchcancel' }[a.type] || fail('type: unknown touch event type');
        const ended = name === 'touchend' || name === 'touchcancel', how = { pointerType: 'touch', modifiers: a.modifiers, buttons: ended ? 0 : 1 };
        const pointer = { touchstart: 'pointerdown', touchmove: 'pointermove', touchend: 'pointerup', touchcancel: 'pointercancel' }[name];
        if (name === 'touchstart') { lendCapture(w); pressing = true; }
        fire(hearer(node), pointer, at, how, { button: name === 'touchmove' ? -1 : 0 });
        if (ended) { letGo(); pressing = false; }
        let allowed = true;
        if (w.TouchEvent && w.Touch) {
          try {
            const list = points.map((p, i) => new w.Touch({ identifier: p.id || i, target: node, clientX: p.x - shift.x, clientY: p.y - shift.y, screenX: p.x, screenY: p.y, pageX: p.x - shift.x + w.scrollX, pageY: p.y - shift.y + w.scrollY }));
            const changed = ended ? [new w.Touch({ identifier: 0, target: node, clientX: at.x, clientY: at.y, screenX: at.x, screenY: at.y, pageX: at.x + w.scrollX, pageY: at.y + w.scrollY })] : list;
            allowed = node.dispatchEvent(new w.TouchEvent(name, Object.assign({ bubbles: true, cancelable: true, composed: true, view: w, touches: list, targetTouches: list, changedTouches: changed }, keysHeld(a.modifiers))));
          } catch (e) {}
        }
        if (name === 'touchstart') touched = { node, x: found.x, y: found.y, shift, start: at, moved: false, prevented: !allowed, last: first };
        else if (touched) {
          if (name === 'touchmove') {
            const was = { x: touched.last.x - shift.x, y: touched.last.y - shift.y };
            if (Math.hypot(at.x - touched.start.x, at.y - touched.start.y) > 8) touched.moved = true;
            if (allowed && touched.moved && !touched.prevented) scroll(node, was.x - at.x, was.y - at.y);
          }
          touched.last = first;
          if (name === 'touchend') {
            const tap = !touched.moved && !touched.prevented && allowed;
            touched = null;
            if (tap) {
              const base = { x: first.x, y: first.y, button: 'left', clickCount: 1, modifiers: a.modifiers, pointerType: 'touch' };
              E.mouse(Object.assign({}, base, { type: 'mousePressed', buttons: 1 }));
              E.mouse(Object.assign({}, base, { type: 'mouseReleased' }));
            }
          } else if (ended) touched = null;
        }
        return {};
      };

      // MARK: Keys

      /** Puts text where the caret is, as typing does. */
      const type = (text) => {
        const node = active();
        if (!editable(node)) return false;
        const document = node.ownerDocument, before = isField(node) ? node.value : null;
        const w = view(node);
        if (!['date', 'time', 'datetime-local', 'month', 'week'].includes(node.type)) {
          try { if (document.execCommand('insertText', false, text) && (before === null || node.value !== before || !text)) return true; } catch (e) {}
        }
        if (before === null) return false;
        if (!node.dispatchEvent(new w.InputEvent('beforeinput', { bubbles: true, cancelable: true, composed: true, inputType: 'insertText', data: text }))) return true;
        let from = null, to = null;
        try { from = node.selectionStart; to = node.selectionEnd; } catch (e) {}
        if (from === null || from === undefined) { from = ['number', 'email'].includes(node.type) ? before.length : 0; to = before.length; }
        setNative(node, before.slice(0, from) + text + before.slice(to));
        try { node.setSelectionRange(from + text.length, from + text.length); } catch (e) {}
        node.dispatchEvent(new w.InputEvent('input', { bubbles: true, composed: true, inputType: 'insertText', data: text }));
        return true;
      };
      E.insertText = (a) => {
        const node = active();
        if (isFrame(node) && !inner(node)) return { into: frameIndex(node) };
        type(a.text);
        return {};
      };

      const command = (name, value) => { try { return active().ownerDocument.execCommand(name, false, value); } catch (e) { return false; } };
      let clipboard = null;
      const selected = () => { const node = active(); if (isField(node)) { try { return node.value.slice(node.selectionStart, node.selectionEnd); } catch (e) { return ''; } } return String(view(node).getSelection() || ''); };
      const selectAll = () => { const node = active(); if (isField(node) && node.select) node.select(); else if (node.isContentEditable) view(node).getSelection().selectAllChildren(node); else command('selectAll'); };
      const caret = (node, direction, by, extend) => {
        if (isField(node)) {
          let start, end;
          try { start = node.selectionStart; end = node.selectionEnd; } catch (e) { return; }
          if (start === null) return;
          const back = node.selectionDirection === 'backward', anchor = back ? end : start, moving = back ? start : end, text = node.value;
          let to = moving;
          const forward = direction === 'forward';
          if (by === 'character') to = !extend && start !== end ? (forward ? end : start) : moving + (forward ? 1 : -1);
          else if (by === 'word') { const rest = forward ? text.slice(moving).match(/^\s*\S+/) : text.slice(0, moving).match(/\S+\s*$/); to = rest ? moving + (forward ? rest[0].length : -rest[0].length) : forward ? text.length : 0; }
          else if (by === 'lineboundary') { const at = forward ? text.indexOf('\n', moving) : text.lastIndexOf('\n', moving - 1) + 1; to = at < 0 ? text.length : at; }
          else if (by === 'line') {
            const lineStart = text.lastIndexOf('\n', moving - 1) + 1, column = moving - lineStart;
            if (forward) { const next = text.indexOf('\n', moving); if (next < 0) to = text.length; else { const stop = text.indexOf('\n', next + 1); to = Math.min(next + 1 + column, stop < 0 ? text.length : stop); } }
            else if (!lineStart) to = 0;
            else { const previous = text.lastIndexOf('\n', lineStart - 2) + 1; to = Math.min(previous + column, lineStart - 1); }
          } else to = forward ? text.length : 0;
          to = Math.min(text.length, Math.max(0, to));
          if (extend) node.setSelectionRange(Math.min(anchor, to), Math.max(anchor, to), to < anchor ? 'backward' : 'forward'); else node.setSelectionRange(to, to);
        } else view(node).getSelection().modify(extend ? 'extend' : 'move', direction, by);
      };
      const erase = (forward, by) => {
        const node = active();
        if (!editable(node)) return;
        if (by !== 'character' && !selected()) caret(node, forward ? 'forward' : 'backward', by, true);
        const before = isField(node) ? node.value : null;
        if (selected() === '' && before === '') return;
        command(forward && !selected() ? 'forwardDelete' : 'delete');
        if (before === null || node.value !== before) return;
        let from, to;
        try { from = node.selectionStart; to = node.selectionEnd; } catch (e) {}
        if (from === null || from === undefined) { from = before.length; to = from; }
        if (from === to) { if (forward) to += 1; else from -= 1; }
        if (from < 0) return;
        setNative(node, before.slice(0, from) + before.slice(to));
        try { node.setSelectionRange(from, from); } catch (e) {}
        node.dispatchEvent(new (view(node).InputEvent)('input', { bubbles: true, composed: true, inputType: forward ? 'deleteContentForward' : 'deleteContentBackward' }));
      };
      const tabbable = (document) => {
        const list = [];
        const walk = (root) => {
          for (const node of root.querySelectorAll('*')) {
            if (focusable(node) && node.tabIndex >= 0 && !(isFrame(node)) && node.getClientRects().length && view(node).getComputedStyle(node).visibility !== 'hidden') list.push(node);
            if (node.shadowRoot) walk(node.shadowRoot);
            if (isFrame(node) && inner(node)) walk(inner(node));
          }
        };
        const modal = [...document.querySelectorAll('dialog[open]')].filter((item) => item.matches(':modal')).pop();
        walk(modal || document);
        return [...list.filter((node) => node.tabIndex > 0).sort((a, b) => a.tabIndex - b.tabIndex), ...list.filter((node) => node.tabIndex === 0)];
      };
      const submit = (node) => {
        const form = node.form;
        if (typedInto && typedInto.node === node && node.value !== typedInto.value) { typedInto.value = node.value; node.dispatchEvent(new (view(node).Event)('change', { bubbles: true })); }
        if (!form) return;
        const button = [...form.elements].find((item) => (item.localName === 'button' || item.localName === 'input') && (item.type === 'submit' || item.type === 'image'));
        if (button) { if (!button.disabled) button.click(); return; }
        if ([...form.elements].filter((item) => item.localName === 'input' && editableTypes.has(item.type)).length <= 1) form.requestSubmit();
      };
      const choose = (node, by, to) => {
        const enabled = [...node.options].filter((option) => !option.disabled), now = enabled.indexOf(node.selectedOptions[0]);
        const option = enabled[to !== undefined ? to < 0 ? enabled.length - 1 : to : Math.min(enabled.length - 1, Math.max(0, now + by))];
        if (!option || option.selected && !node.multiple) return;
        node.selectedIndex = option.index;
        for (const name of ['input', 'change']) node.dispatchEvent(new (view(node).Event)(name, { bubbles: true }));
      };
      const commands = {
        selectAll, copy: () => { clipboard = selected(); command('copy'); }, cut: () => { clipboard = selected(); command('copy'); erase(false, 'character'); },
        paste: () => { if (clipboard !== null) type(clipboard); else command('paste'); }, undo: () => command('undo'), redo: () => command('redo'),
        deleteBackward: () => erase(false, 'character'), deleteForward: () => erase(true, 'character'), deleteWordBackward: () => erase(false, 'word'), deleteWordForward: () => erase(true, 'word'),
        deleteToBeginningOfLine: () => erase(false, 'lineboundary'), deleteToEndOfLine: () => erase(true, 'lineboundary'),
        bold: () => command('bold'), italic: () => command('italic'), underline: () => command('underline'),
      };
      for (const [name, direction, by] of [['Left', 'backward', 'character'], ['Right', 'forward', 'character'], ['Up', 'backward', 'line'], ['Down', 'forward', 'line'], ['WordLeft', 'backward', 'word'], ['WordRight', 'forward', 'word'],
        ['ToBeginningOfLine', 'backward', 'lineboundary'], ['ToEndOfLine', 'forward', 'lineboundary'], ['ToBeginningOfDocument', 'backward', 'documentboundary'], ['ToEndOfDocument', 'forward', 'documentboundary']]) {
        commands['move' + name] = () => { const node = active(); if (editable(node)) caret(node, direction, by, false); };
        commands['move' + name + 'AndModifySelection'] = () => { const node = active(); if (editable(node)) caret(node, direction, by, true); };
      }

      const codes = { Enter: 13, Tab: 9, Backspace: 8, Escape: 27, Delete: 46, ArrowLeft: 37, ArrowUp: 38, ArrowRight: 39, ArrowDown: 40, Home: 36, End: 35, PageUp: 33, PageDown: 34, ' ': 32, Shift: 16, Control: 17, Alt: 18, Meta: 91, CapsLock: 20, Insert: 45 };
      const press = (name, node, a, keyCode, key) => {
        const w = view(node), event = new w.KeyboardEvent(name, Object.assign({ bubbles: true, cancelable: true, composed: true, view: w, key, code: a.code || '', location: a.location || 0, repeat: !!a.autoRepeat, keyCode, charCode: name === 'keypress' ? keyCode : 0 }, keysHeld(a.modifiers)));
        if (event.keyCode !== keyCode) { Object.defineProperty(event, 'keyCode', { get: () => keyCode }); Object.defineProperty(event, 'which', { get: () => keyCode }); }
        return node.dispatchEvent(event);
      };
      /** Whether WebKit pressed a button or sent a form of its own accord, as it does for some made-up keys. */
      const acted = (node, work) => {
        const w = view(node);
        let seen = false;
        const note = () => { seen = true; };
        for (const name of ['click', 'submit']) w.addEventListener(name, note, true);
        const allowed = work();
        for (const name of ['click', 'submit']) w.removeEventListener(name, note, true);
        return !allowed || seen;
      };
      const spaced = (node) => node.localName === 'button' || node.localName === 'summary' || node.localName === 'input' && ['checkbox', 'radio', 'button', 'submit', 'reset', 'file', 'color'].includes(node.type);

      E.key = (a) => {
        let node = active();
        if (isFrame(node) && !inner(node)) return { into: frameIndex(node) };
        const text = a.text || '';
        const key = a.key && a.key !== 'Unidentified' ? a.key : text === '\r' || text === '\n' ? 'Enter' : text === '\t' ? 'Tab' : text;
        const upper = key.length === 1 ? key.toUpperCase().charCodeAt(0) : 0;
        const keyCode = a.windowsVirtualKeyCode || codes[key] || (/^F\d+$/.test(key) ? 111 + Number(key.slice(1)) : upper);
        const bits = a.modifiers || 0, control = !!(bits & 6), alt = !!(bits & 1), shift = !!(bits & 8);
        if (a.type === 'keyUp') {
          const done = acted(node, () => press('keyup', node, a, keyCode, key));
          if (!done && key === ' ' && spacePressed === node && spaced(node) && !node.disabled) node.click();
          if (key === ' ') spacePressed = null;
          return {};
        }
        if (a.type === 'char') { if (press('keypress', node, a, text.charCodeAt(0) || 0, text) && text) type(text === '\r' ? '\n' : text); return {}; }
        if (!press('keydown', node, a, keyCode, key)) return {};
        // The page may have moved the keyboard on.
        node = active();
        if (a.commands && a.commands.length) { for (const name of a.commands) { const known = commands[name.replace(/:$/, '')]; if (known) known(); } return {}; }
        const canType = editable(node);
        if (control && !alt && key.length === 1) {
          const known = { a: 'selectAll', c: 'copy', x: 'cut', v: 'paste', z: shift ? 'redo' : 'undo', y: 'redo', b: 'bold', i: 'italic', u: 'underline' }[key.toLowerCase()];
          if (known && (canType || ['selectAll', 'copy'].includes(known))) commands[known]();
          return {};
        }
        const by = bits & 4 ? 'lineboundary' : alt || bits & 2 ? 'word' : 'character';
        const page = (dx, dy) => scroll(node && node.nodeType === 1 && node !== document.body ? node : document.scrollingElement || document.documentElement, dx, dy);
        switch (key) {
          case 'Enter': {
            if (acted(node, () => press('keypress', node, a, 13, 'Enter'))) break;
            if (node.localName === 'textarea' && canType) type('\n');
            else if (node.isContentEditable) command(shift ? 'insertLineBreak' : 'insertParagraph');
            else if (node.localName === 'input' && !spaced(node)) submit(node);
            else if (['a', 'button', 'summary', 'area'].includes(node.localName) || node.localName === 'input') { if (!node.disabled) node.click(); }
            break;
          }
          case 'Tab': {
            const list = tabbable(document), at = list.indexOf(node), to = list[(at + (shift ? -1 : 1) + list.length) % list.length];
            if (!to) break;
            focus(at < 0 && shift ? list[list.length - 1] : to);
            if (isField(to) && to.select && editable(to)) { try { to.select(); } catch (e) {} }
            to.scrollIntoView({ block: 'nearest', inline: 'nearest', behavior: 'instant' });
            break;
          }
          case 'Backspace': erase(false, by); break;
          case 'Delete': erase(true, by); break;
          case 'Escape': {
            const dialog = [...node.ownerDocument.querySelectorAll('dialog[open]')].filter((item) => item.matches(':modal')).pop();
            if (dialog) { if (dialog.dispatchEvent(new (view(dialog).Event)('cancel', { cancelable: true }))) dialog.close(); }
            else { const shown = [...node.ownerDocument.querySelectorAll('[popover]:not([popover=manual])')].filter((item) => item.matches(':popover-open')).pop(); if (shown) shown.hidePopover(); }
            break;
          }
          case 'ArrowLeft': case 'ArrowRight': case 'ArrowUp': case 'ArrowDown': {
            const forward = key === 'ArrowRight' || key === 'ArrowDown', upright = key === 'ArrowUp' || key === 'ArrowDown';
            if (node.localName === 'select') choose(node, forward ? 1 : -1);
            else if (node.localName === 'input' && (node.type === 'range' || node.type === 'number' && upright)) {
              const more = node.type === 'range' ? key === 'ArrowRight' || key === 'ArrowUp' : key === 'ArrowUp';
              try { if (more) node.stepUp(); else node.stepDown(); } catch (e) { break; }
              for (const name of ['input', 'change']) node.dispatchEvent(new (view(node).Event)(name, { bubbles: true }));
            } else if (node.localName === 'input' && node.type === 'radio') {
              const all = [...node.ownerDocument.querySelectorAll('input[type=radio]')].filter((item) => item.name === node.name && item.form === node.form && !item.disabled);
              const to = all[(all.indexOf(node) + (forward ? 1 : -1) + all.length) % all.length];
              if (to && to !== node) { focus(to); to.click(); }
            } else if (canType) caret(node, forward ? 'forward' : 'backward', upright ? bits & 4 ? 'documentboundary' : 'line' : by, shift);
            else page(upright ? 0 : forward ? 40 : -40, upright ? forward ? 40 : -40 : 0);
            break;
          }
          case 'Home': case 'End': {
            const end = key === 'End';
            if (node.localName === 'select') choose(node, 0, end ? -1 : 0);
            else if (canType) caret(node, end ? 'forward' : 'backward', control ? 'documentboundary' : 'lineboundary', shift);
            else page(0, end ? 1e9 : -1e9);
            break;
          }
          case 'PageUp': case 'PageDown': page(0, (key === 'PageDown' ? 1 : -1) * innerHeight * 0.875); break;
          case ' ':
            if (spaced(node)) { spacePressed = node; break; }
            // falls through
          default: {
            // A key that types: `rawKeyDown` leaves that to the `char` after it.
            const typed = text || (a.type === 'rawKeyDown' || key.length !== 1 || control ? '' : key);
            if (!typed || control) break;
            if (!press('keypress', node, a, typed.charCodeAt(0), typed)) break;
            if (canType) type(typed);
            else if (typed === ' ') page(0, (shift ? -1 : 1) * innerHeight * 0.875);
          }
        }
        return {};
      };
      let spacePressed = null;

      // MARK: The page

      E.metrics = () => {
        const v = window.visualViewport, d = document.documentElement;
        const layout = { pageX: Math.round(scrollX), pageY: Math.round(scrollY), clientWidth: d.clientWidth, clientHeight: innerHeight };
        const visual = { offsetX: v.offsetLeft, offsetY: v.offsetTop, pageX: v.pageLeft, pageY: v.pageTop, clientWidth: v.width, clientHeight: v.height, scale: v.scale, zoom: 1 };
        const content = { x: 0, y: 0, width: d.scrollWidth, height: d.scrollHeight };
        return { layoutViewport: layout, visualViewport: visual, contentSize: content, cssLayoutViewport: layout, cssVisualViewport: visual, cssContentSize: content };
      };
      /** Which of its parent's frames each window up to the top one is. */
      E.path = () => {
        const path = [];
        for (let w = window; w !== w.parent; w = w.parent) {
          let index = -1;
          for (let i = 0; i < w.parent.length; i++) if (w.parent[i] === w) { index = i; break; }
          path.unshift(index);
        }
        return { context, path, url: location.href, origin: self.origin, name: window.name, secure: isSecureContext, ready: document.readyState };
      };

      const post = (method, params) => { try { window.webkit.messageHandlers.tuffDebugger.postMessage(JSON.stringify({ method, params })); } catch (e) {} };

      let consoleOn = false;
      E.watchConsole = () => {
        if (consoleOn) return {};
        consoleOn = true;
        const names = { log: 'log', info: 'info', warn: 'warning', error: 'error', debug: 'debug', trace: 'trace', dir: 'dir', table: 'table', assert: 'assert', group: 'startGroup', groupCollapsed: 'startGroupCollapsed', groupEnd: 'endGroup', clear: 'clear' };
        for (const name of Object.keys(names)) {
          const native = console[name];
          if (typeof native !== 'function') continue;
          console[name] = function (...given) {
            if (name !== 'assert' || !given[0]) {
              try { post('Runtime.consoleAPICalled', { type: names[name], args: (name === 'assert' ? given.slice(1) : given).slice(0, 50).map((item) => remote(item, { objectGroup: 'console' })), executionContextId: context, timestamp: Date.now(), stackTrace: { callFrames: [] } }); } catch (e) {}
            }
            return native.apply(this, given);
          };
        }
        const report = (error, text, url, lineNumber, columnNumber) => post('Runtime.exceptionThrown', { timestamp: Date.now(), exceptionDetails: { exceptionId: nextObject++, text, url, lineNumber, columnNumber, executionContextId: context, stackTrace: { callFrames: calls(error) }, exception: remote(error, { objectGroup: 'console' }) } });
        addEventListener('error', (event) => { if (event.error || event.message) report(event.error || event.message, 'Uncaught', event.filename, (event.lineno || 1) - 1, event.colno || 0); });
        addEventListener('unhandledrejection', (event) => report(event.reason, 'Uncaught (in promise)', location.href, 0, 0));
        return {};
      };

      E.bind = (name) => {
        window[name] = (payload) => post('Runtime.bindingCalled', { name, payload: String(payload), executionContextId: context });
        return {};
      };
      E.unbind = (name) => { delete window[name]; return {}; };

      // MARK: Requests
      //
      // WebKit tells no app of a page's requests. A page's own (fetch, XMLHttpRequest) are seen as they're made, and can be
      // held up; everything else is told of once it's in, as the page itself could look up.

      const bodies = new Map(), waiting = new Map();
      let nextRequest = 1, network = false, patterns = null, hooked = false;
      const now = () => (performance.timeOrigin + performance.now()) / 1000;
      const keep = (id, body, base64Encoded) => { bodies.set(id, { body, base64Encoded }); if (bodies.size > 100) bodies.delete(bodies.keys().next().value); };
      const glob = (pattern) => new RegExp('^' + String(pattern).replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\\\\([*?])/g, '\\$1').replace(/\*/g, '.*').replace(/\?/g, '.') + '$');
      const wants = (url, kind) => patterns && patterns.some((item) => (!item.resourceType || item.resourceType === kind) && item.requestStage !== 'Response' && item.match.test(url));
      const absolute = (url) => { try { return new URL(url, document.baseURI).href; } catch (e) { return String(url); } };
      const listed = (headers) => { const out = {}; try { new Headers(headers || {}).forEach((value, key) => { out[key] = value; }); } catch (e) {} return out; };
      const began = (id, url, method, headers, postData, kind) => {
        if (network) post('Network.requestWillBeSent', { requestId: id, loaderId: '', documentURL: location.href, request: { url, method, headers, postData, hasPostData: postData !== undefined, initialPriority: 'High', referrerPolicy: 'strict-origin-when-cross-origin' }, timestamp: now(), wallTime: Date.now() / 1000, initiator: { type: 'script' }, type: kind, redirectHasExtraInfo: false });
      };
      const answered = (id, url, status, statusText, headers, kind) => {
        if (network) post('Network.responseReceived', { requestId: id, loaderId: '', timestamp: now(), type: kind, hasExtraInfo: false, response: { url, status, statusText, headers, mimeType: (headers['content-type'] || '').split(';')[0], connectionReused: false, connectionId: 0, encodedDataLength: 0, securityState: isSecureContext ? 'secure' : 'insecure' } });
      };
      const ended = (id, length) => { if (network) post('Network.loadingFinished', { requestId: id, timestamp: now(), encodedDataLength: length || 0 }); };
      const broke = (id, kind, text, canceled) => { if (network) post('Network.loadingFailed', { requestId: id, timestamp: now(), type: kind, errorText: text, canceled: !!canceled }); };
      const pause = (id, url, method, headers, postData, kind) => new Promise((resolve) => {
        const requestId = 'interception-' + context + '.' + nextRequest++;
        waiting.set(requestId, resolve);
        post('Fetch.requestPaused', { requestId, networkId: id, resourceType: kind, request: { url, method, headers, postData, hasPostData: postData !== undefined, initialPriority: 'High', referrerPolicy: 'strict-origin-when-cross-origin' } });
      });
      const bytes = (base64) => Uint8Array.from(atob(base64 || ''), (letter) => letter.charCodeAt(0));
      const text64 = (value) => { try { return new TextDecoder().decode(bytes(value)); } catch (e) { return value; } };
      const pairs = (list) => (list || []).map((item) => [item.name, String(item.value)]);

      const hook = () => {
        if (hooked) return;
        hooked = true;
        const nativeFetch = window.fetch;
        window.fetch = async function (input, init) {
          if (!network && !patterns) return nativeFetch.apply(this, arguments);
          let request;
          try { request = new Request(input, init); } catch (e) { return nativeFetch.apply(this, arguments); }
          const id = context + '.' + nextRequest++, url = request.url, kind = 'Fetch';
          let postData;
          if (init && typeof init.body === 'string') postData = init.body; else if (init && init.body instanceof URLSearchParams) postData = String(init.body);
          let headers = listed(request.headers);
          began(id, url, request.method, headers, postData, kind);
          if (wants(url, kind)) {
            const decision = await pause(id, url, request.method, headers, postData, kind);
            if (decision.action === 'fail') { broke(id, kind, 'net::ERR_' + String(decision.errorReason || 'Failed').replace(/([a-z])([A-Z])/g, '$1_$2').toUpperCase()); throw new TypeError('Failed to fetch'); }
            if (decision.action === 'fulfill') {
              const empty = [101, 204, 205, 304].includes(decision.responseCode), made = new Response(empty ? null : bytes(decision.body), { status: Math.max(200, decision.responseCode), statusText: decision.responsePhrase || '', headers: pairs(decision.responseHeaders) });
              Object.defineProperty(made, 'url', { value: url });
              keep(id, decision.body || '', true);
              answered(id, url, decision.responseCode, decision.responsePhrase || '', listed(pairs(decision.responseHeaders)), kind);
              ended(id);
              return made;
            }
            const changed = {};
            if (decision.method) changed.method = decision.method;
            if (decision.headers) changed.headers = pairs(decision.headers);
            if (decision.postData !== undefined) changed.body = text64(decision.postData);
            if (Object.keys(changed).length || decision.url) request = new Request(decision.url ? new Request(decision.url, request) : request, changed);
          }
          let response;
          try { response = await nativeFetch.call(this, request); } catch (error) { broke(id, kind, String(error && error.message || error), error && error.name === 'AbortError'); throw error; }
          headers = listed(response.headers);
          answered(id, response.url || url, response.status, response.statusText, headers, kind);
          if (network) {
            const type = headers['content-type'] || '';
            if (/text|json|xml|javascript|urlencoded/.test(type) && !/event-stream/.test(type) && Number(headers['content-length'] || 0) < 5e6) response.clone().text().then((body) => { keep(id, body, false); ended(id, body.length); }, () => ended(id)); else ended(id, Number(headers['content-length'] || 0));
          }
          return response;
        };
        const X = XMLHttpRequest.prototype, open = X.open, send = X.send, header = X.setRequestHeader, about = new WeakMap();
        X.open = function (method, url, ...rest) { about.set(this, { method: String(method).toUpperCase(), url: absolute(url), headers: {}, async: rest[0] !== false, rest }); return open.call(this, method, url, ...rest); };
        X.setRequestHeader = function (name, value) { const info = about.get(this); if (info) info.headers[name] = String(value); return header.call(this, name, value); };
        X.send = function (body) {
          const info = about.get(this);
          if (!info || !network && !patterns) return send.call(this, body);
          const id = context + '.' + nextRequest++, kind = 'XHR', postData = typeof body === 'string' ? body : undefined;
          began(id, info.url, info.method, info.headers, postData, kind);
          this.addEventListener('loadend', () => {
            if (!this.status) return broke(id, kind, 'net::ERR_FAILED');
            const headers = {};
            for (const row of this.getAllResponseHeaders().trim().split(/[\r\n]+/)) { const at = row.indexOf(':'); if (at > 0) headers[row.slice(0, at).trim().toLowerCase()] = row.slice(at + 1).trim(); }
            answered(id, this.responseURL || info.url, this.status, this.statusText, headers, kind);
            try { const text = this.responseType === '' || this.responseType === 'text' ? this.responseText : this.responseType === 'json' ? JSON.stringify(this.response) : null; if (text !== null && text.length < 5e6) keep(id, text, false); } catch (e) {}
            ended(id);
          });
          if (!info.async || !wants(info.url, kind)) return send.call(this, body);
          pause(id, info.url, info.method, info.headers, postData, kind).then((decision) => {
            if (decision.action === 'fail') { this.dispatchEvent(new ProgressEvent('error')); this.dispatchEvent(new ProgressEvent('loadend')); return; }
            if (decision.action === 'fulfill') {
              const raw = bytes(decision.body), text = new TextDecoder().decode(raw), headers = pairs(decision.responseHeaders);
              const value = this.responseType === 'json' ? (() => { try { return JSON.parse(text); } catch (e) { return null; } })() : this.responseType === 'arraybuffer' ? raw.buffer : this.responseType === 'blob' ? new Blob([raw]) : text;
              const fixed = { readyState: 4, status: decision.responseCode, statusText: decision.responsePhrase || '', response: value, responseText: text, responseURL: info.url };
              for (const name of Object.keys(fixed)) Object.defineProperty(this, name, { configurable: true, get: () => fixed[name] });
              this.getAllResponseHeaders = () => headers.map(([name, item]) => name.toLowerCase() + ': ' + item).join('\r\n');
              this.getResponseHeader = (name) => { const found = headers.find((item) => item[0].toLowerCase() === String(name).toLowerCase()); return found ? found[1] : null; };
              for (const name of ['readystatechange', 'load', 'loadend']) this.dispatchEvent(name === 'readystatechange' ? new Event(name) : new ProgressEvent(name, { loaded: raw.length, total: raw.length, lengthComputable: true }));
              return;
            }
            if (decision.url && decision.url !== info.url || decision.method || decision.headers) {
              const { responseType, timeout, withCredentials } = this;
              open.call(this, decision.method || info.method, decision.url || info.url, ...info.rest);
              Object.assign(this, { responseType, timeout, withCredentials });
              for (const [name, value] of decision.headers ? pairs(decision.headers) : Object.entries(info.headers)) { try { header.call(this, name, value); } catch (e) {} }
            }
            send.call(this, decision.postData !== undefined ? text64(decision.postData) : body);
          });
        };
      };
      const kinds = { img: 'Image', image: 'Image', css: 'Stylesheet', link: 'Stylesheet', script: 'Script', iframe: 'Document', frame: 'Document', font: 'Font', video: 'Media', audio: 'Media', beacon: 'Ping', track: 'TextTrack' };
      let watching = null;
      E.watchNetwork = (on) => {
        network = on;
        if (on) hook();
        if (on && !watching) {
          watching = new PerformanceObserver((list) => {
            for (const entry of list.getEntries()) {
              if (entry.initiatorType === 'fetch' || entry.initiatorType === 'xmlhttprequest') continue;
              const id = context + '.' + nextRequest++, type = kinds[entry.initiatorType] || 'Other', at = (time) => (performance.timeOrigin + time) / 1000;
              post('Network.requestWillBeSent', { requestId: id, loaderId: '', documentURL: location.href, request: { url: entry.name, method: 'GET', headers: {}, initialPriority: 'Medium', referrerPolicy: 'strict-origin-when-cross-origin' }, timestamp: at(entry.startTime), wallTime: at(entry.startTime), initiator: { type: 'parser' }, type, redirectHasExtraInfo: false });
              post('Network.responseReceived', { requestId: id, loaderId: '', timestamp: at(entry.responseStart || entry.responseEnd), type, hasExtraInfo: false, response: { url: entry.name, status: entry.responseStatus || 200, statusText: '', headers: {}, mimeType: entry.contentType || '', connectionReused: false, connectionId: 0, encodedDataLength: entry.encodedBodySize || 0, securityState: 'unknown' } });
              post('Network.loadingFinished', { requestId: id, timestamp: at(entry.responseEnd), encodedDataLength: entry.transferSize || entry.encodedBodySize || 0 });
            }
          });
          try { watching.observe({ type: 'resource' }); } catch (e) {}
        } else if (!on && watching) { watching.disconnect(); watching = null; }
        return {};
      };
      E.intercept = (list) => {
        patterns = list ? list.map((item) => Object.assign({}, item, { match: glob(item.urlPattern || '*') })) : null;
        if (patterns) hook(); else { for (const resolve of waiting.values()) resolve({ action: 'continue' }); waiting.clear(); }
        return {};
      };
      E.resolve = (id, decision) => { const resolve = waiting.get(id); if (!resolve) fail('Invalid InterceptionId.'); waiting.delete(id); resolve(decision); return {}; };
      E.body = (id) => bodies.get(id) || fail('No resource with given identifier found');

      return E;
    }
    """#
}
