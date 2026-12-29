// Evaluated only in the page tools' isolated world. Keep the shared script's
// notification in that world too. Sites never get a host message handler.
async (run, preferred, install) => {
  if (window.__tuffTranslation) {
    window.__tuffTranslation = null;
    window.__tuffTranslate.restore();
    window.__tuffNotify?.();
    return {restored:true};
  }
  if (!window.__tuffTranslate) {
    let changed = false, waiting;
    window.__tuffNotify = () => { changed = true; waiting?.(); };
    window.__tuffMore = async () => {
      if (!changed) await new Promise(resolve => { waiting = resolve; });
      waiting = null;
      changed = false;
      return true;
    };
    install({messageHandlers:{tuffTranslate:{postMessage:window.__tuffNotify}}});
  }

  window.__tuffTranslation = run;
  const page = window.__tuffTranslate;
  const sample = page.sample();
  const target = preferred || navigator.language || 'en';
  let source = sample.lang;
  if (typeof LanguageDetector !== 'undefined') {
    let detector;
    try {
      if (await LanguageDetector.availability() === 'available') {
        detector = await LanguageDetector.create();
        const [detected] = await detector.detect(sample.text);
        if (detected?.confidence > .8 &&
            !(detected.detectedLanguage.startsWith('zh') && /^zh[-_]/i.test(source))) {
          source = detected.detectedLanguage;
        }
      }
    } catch {} finally { detector?.destroy(); }
  }
  if (window.__tuffTranslation !== run) return null;
  const code = tag => {
    try {
      const locale = new Intl.Locale(tag.replaceAll('_','-'));
      return locale.language === 'zh' ? 'zh-' + locale.maximize().script : locale.language;
    } catch { return ''; }
  };
  if (source && code(source) && code(source) === code(target)) {
    window.__tuffTranslation = null;
    return {same:true};
  }

  // An already installed WebView2 translator also works offline. Calling
  // create() for a "downloadable" pair would skip the user's download choice.
  if (source && typeof Translator !== 'undefined') {
    let translator;
    try {
      const languages = {sourceLanguage:source, targetLanguage:target};
      if (await Translator.availability(languages) === 'available') {
        translator = await Translator.create(languages);
        if (window.__tuffTranslation !== run) return null;
        for (const [id, text] of page.collect()) {
          const answer = await translator.translate(text);
          if (window.__tuffTranslation !== run) return null;
          page.apply([[id,answer]]);
        }
        return {local:true};
      }
    } catch {
      if (window.__tuffTranslation !== run) return null;
      page.restore();
    } finally { translator?.destroy(); }
  }
  return window.__tuffTranslation === run ? {source,target} : null;
}
