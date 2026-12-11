#!/usr/bin/env python3
"""make-site.py <folder> : writes the pages the page-load benchmarks use.

simple.html   one small document (what every new web process pays before its first paint)
heavy.html    12,000 elements, 3,000 links, 210 subresources and 24 frames (what every frame pays)
adtest.html   elements the filter lists hide, some added late; `report()` says which are hidden
"""
import base64, os, random, sys
out = sys.argv[1]
os.makedirs(out, exist_ok=True)
random.seed(7)
def write(name, text, mode="w"):
    with open(os.path.join(out, name), mode) as f: f.write(text)
head = '<!doctype html><html><head><meta charset="utf-8"><link rel="icon" href="data:,">'
write("simple.html", head + "<title>Simple</title><style>body{font:16px -apple-system;margin:40px}</style></head><body><h1>Simple page</h1><p>"
      + " ".join("word%d" % i for i in range(400)) + "</p></body></html>")
write("frame.html", head + '<title>f</title><script src="s.js?f=1"></script></head><body><p>frame</p><img src="p.png?f=1"><script>document.body.dataset.x=1</script></body></html>')
write("s.js", "window.__n=(window.__n||0)+1;\n")
write("c.css", ".x{color:red}\n")
write("p.png", base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="), "wb")
parts = [head + "<title>Heavy</title>"]
parts += ['<link rel="stylesheet" href="c.css?i=%d">' % i for i in range(20)]
parts += ['<script src="s.js?i=%d"></script>' % i for i in range(40)]
parts.append("</head><body><h1>Heavy page</h1>")
for i in range(3000):
    parts.append('<div class="row r%d"><span class="a">item %d</span> <a href="#%d">link</a> <b>%s</b></div>'
                 % (i % 17, i, i, " ".join("w%d" % random.randint(0, 999) for _ in range(6))))
parts += ['<img width=1 height=1 src="p.png?i=%d">' % i for i in range(150)]
parts += ['<iframe width=200 height=60 src="frame.html?i=%d"></iframe>' % i for i in range(24)]
parts.append("<script>window.__done=1</script></body></html>")
write("heavy.html", "\n".join(parts))
# Classes and ids from EasyList's generic hiding rules; `data-t` says what should happen to each.
write("adtest.html", head + """<title>adtest</title></head><body>
<div id="content" class="content">content</div>
<div class="admngrft" data-t="hide">a</div>
<div class="x inline-adblock y" data-t="hide">b</div>
<div id="bottom_adbox" data-t="hide">c</div>
<div class="topAdvert" data-t="hide">d</div>
<div class="TOPADVERT" data-t="show">e (another case)</div>
<div class="desktop ad" data-t="hide">f</div>
<div class="desktop" data-t="show">g</div>
<a href="https://identicaldrench.com/x" data-t="hide">h</a>
<a href="https://example.org/x" data-t="show">i</a>
<div class="adText" data-t="hide">j</div>
<script>
setTimeout(() => { const d = document.createElement('div'); d.className = 'full_ad_row'; d.dataset.t = 'hide'; d.textContent = 'late'; document.body.appendChild(d); }, 900);
window.report = () => [...document.querySelectorAll('[data-t]')].map(e => (getComputedStyle(e).display === 'none') === (e.dataset.t === 'hide') ? 'ok' : 'BAD:' + e.textContent).join(' ');
</script></body></html>""")
print("wrote", out)
