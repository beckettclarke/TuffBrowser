// Only the two download pages need release metadata. The disk image has
// a stable URL, so starting it never waits for a GitHub API response.
const repository = 'https://github.com/beckettclarke/TuffBrowser';
const latest = repository + '/releases/latest';
const cacheKey = 'tuff.release.v3';

async function getRelease() {
  try {
    const cached = JSON.parse(sessionStorage.getItem(cacheKey));
    if (cached && Date.now() - cached.time < 600000) return cached;
  } catch { /* Storage may be unavailable. */ }

  const response = await fetch('https://api.github.com/repos/beckettclarke/TuffBrowser/releases/latest', {
    signal: AbortSignal.timeout(5000)
  });
  if (!response.ok) throw new Error('Release details unavailable');
  const { tag_name: tag, assets } = await response.json();
  const version = tag.replace(/^v/, '');
  const dmg = assets.find(file => file.name === 'Tuff.dmg');
  const zip = assets.find(file => file.name === 'Tuff-' + version + '.zip');
  const release = { version, dmgSize: dmg?.size, zipUrl: zip?.browser_download_url, time: Date.now() };
  try { sessionStorage.setItem(cacheKey, JSON.stringify(release)); } catch {}
  return release;
}

async function prepareInstaller() {
  const params = new URLSearchParams(location.search);
  const zip = params.get('format') === 'zip';
  const auto = params.get('start') === '1';
  const link = document.querySelector('[data-direct]');
  const status = document.querySelector('[data-status]');

  if (auto) history.replaceState(null, '', location.pathname + (zip ? '?format=zip' : ''));
  if (zip) {
    document.querySelector('[data-instructions]').textContent = 'Double-click the Tuff ZIP file in Downloads to extract the app.';
    link.href = latest;
    link.textContent = 'Find ZIP on GitHub';
    status.textContent = 'Looking for the latest ZIP file…';
    const release = await getRelease().catch(() => null);
    if (!release?.zipUrl) {
      status.textContent = 'Choose the Tuff ZIP under Assets on the latest GitHub release.';
      return;
    }
    link.href = release.zipUrl;
    link.textContent = 'Download ZIP';
    status.textContent = 'Get the ZIP for your Apple silicon Mac.';
  }

  if (auto) {
    status.textContent = 'Your download should start automatically. If it doesn’t, use the link below.';
    const frame = document.createElement('iframe');
    frame.hidden = true;
    frame.title = 'Tuff download';
    frame.src = link.href;
    document.body.append(frame);
    setTimeout(() => frame.remove(), 60000);
  }
}

const label = document.querySelector('[data-release]');
if (label) {
  getRelease().then(({ version, dmgSize }) => {
    const size = dmgSize ? ' · ' + (dmgSize / 1000000).toFixed(1) + ' MB' : '';
    label.textContent = 'Tuff ' + version + ' · DMG' + size;
  }).catch(() => { /* Keep the stable download links. */ });
} else {
  prepareInstaller();
}
