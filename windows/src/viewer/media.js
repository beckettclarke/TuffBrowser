async command => {
  const media = [];
  function collect(root) {
    media.push(...root.querySelectorAll('video,audio'));
    for (const frame of root.querySelectorAll('iframe')) {
      if (frame.contentDocument) collect(frame.contentDocument);
    }
  }
  collect(document);
  const playing = media.filter(m => !m.paused && !m.ended);
  const best = list => list.sort((a,b)=>b.clientWidth*b.clientHeight-a.clientWidth*a.clientHeight)[0];
  if (command === 'pictureInPicture') {
    if (document.pictureInPictureElement) return document.exitPictureInPicture();
    const videos = media.filter(e => e.localName === 'video' && e.readyState && e.videoWidth && !e.disablePictureInPicture);
    const video = best(videos.filter(e=>!e.paused)) || best(videos);
    if (!video) return false;
    await video.requestPictureInPicture();
    return true;
  }
  const target = best(playing.filter(m=>!m.muted)) || best(playing) || media.find(m=>m.currentTime>0) || media[0];
  const session = navigator.mediaSession, action = session?.__tuffMedia;
  const run = (key,delta) => typeof action === 'function' && action.call(session,key,delta);
  if (command === 'mediaNext' || command === 'mediaPrevious') {
    const next = command === 'mediaNext';
    if (run(next?'nexttrack':'previoustrack') || run(next?'seekforward':'seekbackward') || run('skip',next?10:-10)) return true;
    if (!target || !isFinite(target.duration)) return false;
    target.currentTime = Math.max(0,Math.min(target.duration,target.currentTime+(next?10:-10)));
  } else if (command === 'mediaPause' || (command === 'mediaPlayPause' && (playing.length || session?.playbackState === 'playing'))) {
    if (!run('pause')) playing.forEach(m=>m.pause());
  } else if (!run('play')) {
    if (!target) return false;
    await target.play();
  }
  return true;
}
