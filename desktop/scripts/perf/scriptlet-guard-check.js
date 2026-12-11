// Differential test: the guarded bundle must call exactly the scriptlets uBO's own lookup would.
//
//   node scriptlet-guard-check.js main|isolated <profile>/ContentBlocker/Advanced [fraction of hosts]
//
// Runs the cached bundle for a few thousand hosts (from its own tables, their subdomains and
// entities, frames under them, and unrelated ones) twice: as it is, and with the guard forced
// to true (uBO's lookup deciding everything). The scriptlet calls made must be the same.
const fs = require('fs'), vm = require('vm');
const world = process.argv[2];
const src = fs.readFileSync(process.argv[3] + '/' + world + '.js', 'utf8');
const marker = 'const __tuffScriptletNeeds = (() => {';
const at = src.indexOf(marker);
if (at < 0) throw new Error('no guard');
const begin = src.slice(0, at);
const guardEnd = src.indexOf('})();', src.indexOf('return (secret, table, ancestors, regexes) => {', at)) + 5;
const guard = src.slice(at, guardEnd), rest = src.slice(guardEnd);
const secret = /\}\)\("([^"]+)"\);/.exec(begin)[1];
// hostnames from every ruleset table (for building test hosts)
const tables = [...rest.matchAll(/const scriptletHostnames = \/\* \d+ \*\/ JSON\.parse\(("(?:[^"\\]|\\.)*")\);|const scriptletHostnames = \/\* \d+ \*\/ (\[.*?\]);\n/g)]
  .map(m => m[1] ? JSON.parse(JSON.parse(m[1])) : JSON.parse(m[2]));
const all = tables.flat();
function run(host, topHost, path, forced) {
  const calls = [];
  const location = { origin: 'https://' + host, pathname: path || '/', ancestorOrigins: topHost ? ['https://' + topHost] : [], hostname: host, href: 'https://' + host + (path || '/') };
  const sandbox = { document: { location }, location, console, URL };
  sandbox.self = sandbox; sandbox.window = sandbox;
  vm.createContext(sandbox);
  vm.runInContext(begin, sandbox);
  const g = sandbox[secret];
  g.functionRefs = g.functionRefs.map((_, i) => (...args) => { calls.push(i + ':' + JSON.stringify(args)); });
  vm.runInContext((forced ? 'const __tuffScriptletNeeds = () => true;' : guard) + rest, sandbox);
  return calls.sort().join('\n');
}
// test hosts
const hosts = new Set(['example.com', 'www.example.com', 'news.ycombinator.com', 'mit.edu', 'www.mit.edu', 'sub.dept.school.edu', 'localhost', 'a.b.c.d.example.co.uk', 'abcde.art', 'x1y2z3.live', 'moon-abc-embed.com', 'moonfile-xyz.com', 'moo-a1-b2-mkay.com', 'github.com', 'youtube.com', 'www.youtube.com', 'google.com']);
let seed = 12345; const rnd = () => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) / 0x7fffffff;
const pick = [];
for (const h of all) if (rnd() < Number(process.argv[4] || 0.08)) pick.push(h);
const ancestors = [];
for (const h of pick) {
  if (h === '*') continue;
  if (h.endsWith('>>')) { const base = h.slice(0, -2).replace(/\.\*$/, '.com'); ancestors.push(base); continue; }
  const base = h.endsWith('.*') ? h.slice(0, -2) + '.com' : h;
  hosts.add(base); if (rnd() < 0.3) hosts.add('www.' + base); if (rnd() < 0.1) hosts.add('a.b.' + base);
  if (h.endsWith('.*') && rnd() < 0.5) hosts.add(h.slice(0, -2) + '.co.uk');
}
let n = 0, bad = 0, withCalls = 0, starOnly = 0, none = 0;
const check = (host, top, path) => {
  const a = run(host, top, path, true), b = run(host, top, path, false);
  n++;
  if (a !== b) { bad++; if (bad <= 5) console.log('MISMATCH', host, top || '', '\n forced:', a.slice(0, 300), '\n guard :', b.slice(0, 300)); }
  if (!a) none++; else if (a.split('\n').length === 1) starOnly++; else withCalls++;
};
for (const h of hosts) check(h);
for (const top of ancestors) { check('player.example.net', top); check('cdn.frames.example.org', 'www.' + top); check(top); }
for (const all2 of ['*']) check('example.org', 'example.com');
console.log(world, 'hosts tested:', n, 'mismatches:', bad, '| no calls:', none, 'one call:', starOnly, 'several:', withCalls);
