(function () {
  function abs(href) { try { return new URL(href, document.baseURI).href; } catch (e) { return null; } }
  function side(sizes) {
    var best = 0;
    String(sizes || '').toLowerCase().split(/\s+/).forEach(function (s) {
      var m = /^(\d+)x(\d+)$/.exec(s); if (m) best = Math.max(best, Math.min(+m[1], +m[2]));
    });
    return best;
  }
  function links(test) {
    return Array.prototype.slice.call(document.querySelectorAll('link[rel][href]')).filter(function (l) {
      return test(' ' + l.rel.toLowerCase() + ' ');
    }).map(function (l) { return { url: abs(l.getAttribute('href')), size: side(l.getAttribute('sizes')) }; })
      .filter(function (l) { return l.url; });
  }
  function meta(name) {
    var m = document.querySelector('meta[name="' + name + '"]');
    return m ? (m.getAttribute('content') || '').trim() : '';
  }
  var manifest = document.querySelector('link[rel~="manifest" i][href]');
  return JSON.stringify({
    title: document.title || '',
    manifest: manifest ? abs(manifest.getAttribute('href')) : null,
    appName: meta('application-name') || meta('apple-mobile-web-app-title'),
    themeColor: meta('theme-color'),
    touchIcons: links(function (r) { return r.indexOf(' apple-touch-icon ') >= 0 || r.indexOf(' apple-touch-icon-precomposed ') >= 0; }),
    icons: links(function (r) { return r.indexOf(' icon ') >= 0; })
  });
})()
