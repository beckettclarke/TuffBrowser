policy => {
  if (policy === 'allow' || typeof HTMLMediaElement === 'undefined') return;
  const started = new WeakSet();
  function allowed(media) {
    if (started.has(media)) return true;
    if (navigator.userActivation?.isActive) {
      started.add(media);
      return true;
    }
    return policy === 'muted' && (media.muted || media.volume === 0);
  }
  const proto = HTMLMediaElement.prototype;
  const pause = proto.pause;
  proto.play = new Proxy(proto.play, {
    apply(play, media, args) {
      if (media instanceof HTMLMediaElement && !allowed(media)) {
        return Promise.reject(new DOMException('Interact with the page before playing media.', 'NotAllowedError'));
      }
      return Reflect.apply(play, media, args);
    }
  });
  function check({target}) {
    if (target instanceof HTMLMediaElement && !target.paused && !allowed(target)) pause.call(target);
  }
  document.addEventListener('play', check, true);
  document.addEventListener('volumechange', check, true);
}
