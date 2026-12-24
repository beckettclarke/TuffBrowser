import WebKit

/// Makes a page bigger or smaller and lays it out again for the room it has, as Safari's zoom does. Not with
/// `WKWebView.pageZoom`: on iOS that grows the page's layout along with its contents, so everything runs off the side.
/// A viewport tag of Tuff's own, after the page's, does it instead: narrower by as much as it's magnified. Text wraps,
/// fixed bars fit and media queries see the new width, and it follows the window's.
@MainActor
enum PageZoom {
    static func apply(_ zoom: Double, to view: WKWebView, desktop: Bool) {
        view.callAsyncJavaScript(script, arguments: ["zoom": zoom, "desktop": desktop], in: nil, in: WebEngine.scriptWorld)
    }

    /// Only a zoomed page is watched, and of it only the head, for a viewport tag that comes or changes later: the last one counts.
    private static let script = """
    let state = window.__tuffZoom;
    if (!state) {
        if (zoom === 1) return;
        const ours = document.createElement('meta');
        ours.name = 'viewport';
        state = window.__tuffZoom = { ours };
        const content = () => {
            const tags = [...document.querySelectorAll('meta[name="viewport" i]')].filter(tag => tag !== ours);
            const given = {}, kept = [];
            for (const part of (tags.at(-1)?.content ?? '').split(/[,;]/)) {
                const [key, value = ''] = part.split('=').map(piece => piece.trim().toLowerCase());
                if (['width', 'height', 'initial-scale', 'minimum-scale', 'maximum-scale'].includes(key)) given[key] = value;
                else if (key) kept.push(part.trim());
            }
            const scale = key => parseFloat(given[key]) > 0 ? parseFloat(given[key]) : null;
            let width = parseFloat(given.width) > 0 ? parseFloat(given.width) : null, initial = scale('initial-scale');
            // What WebKit lays a page out in that says nothing: the view's own width for a desktop version.
            if (!width && !initial && given.width !== 'device-width' && !desktop) width = 980;
            const parts = [];
            if (width) parts.push('width=' + Math.max(1, Math.round(width / state.zoom)));
            // Without a width of its own the page gets the view's, divided by the scale.
            if (initial || !width) parts.push('initial-scale=' + (width ? initial : Math.min(initial ?? 1, 1)) * state.zoom);
            for (const key of ['minimum-scale', 'maximum-scale']) if (scale(key)) parts.push(key + '=' + scale(key) * state.zoom);
            return [...parts, ...kept].join(', ');
        };
        const watch = () => {
            observer.observe(document, { childList: true });
            if (document.documentElement) observer.observe(document.documentElement, { childList: true });
            if (document.head) observer.observe(document.head, { childList: true, subtree: true, attributes: true, attributeFilter: ['content', 'name'] });
        };
        const ofViewport = change => change.target === document || change.target === document.documentElement
            || change.target.name?.toLowerCase() === 'viewport'
            || [...change.addedNodes, ...change.removedNodes].some(node => node.name?.toLowerCase?.() === 'viewport');
        const observer = new MutationObserver(changes => { if (changes.some(ofViewport)) state.update(); });
        state.update = () => {
            if (document.head) {
                // Put in anew each time: WebKit goes by the tag it read last.
                ours.remove();
                ours.content = content();
                document.head.append(ours);
            }
            observer.disconnect();
            if (state.zoom !== 1) watch();
        };
    }
    if (state.zoom === zoom) return;
    state.zoom = zoom;
    state.update();
    """
}
