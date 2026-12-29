import Foundation

/// The page Tuff shows a video on.
///
/// The picture fills the page and the controls lie over it where picture in picture has them,
/// fading while it plays. The filmstrip button slides a second set of controls up from below:
/// the whole video as a strip of its own frames, to step through, copy a still from, or cut a
/// clip out of. The frames come from a second, silent player, made the first time one is needed.
enum VideoPage {
    static func html(for source: VideoSource, accentHex: String, autoplay: Bool) -> String {
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let setup: [String: Any] = [
            "token": source.token, "src": source.address, "name": source.name, "size": source.size,
            "local": source.isLocal, "autoplay": autoplay,
        ]
        let json = (try? JSONSerialization.data(withJSONObject: setup)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let title = escape(source.name)
        // Only the video and what is written here: nothing else may load or run.
        let policy = "default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline'; img-src data: blob:; "
            + "media-src \(source.isLocal ? VideoStream.scheme + ":" : "http: https: blob:")"
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(escape(policy))">
        <meta name="viewport" content="width=device-width">
        <meta name="color-scheme" content="dark">
        <meta name="theme-color" content="#000000">
        <title>\(title)</title>
        <style>:root { --accent: \(accentHex); }\(css)</style>
        </head>
        <body>
        \(body.replacingOccurrences(of: "__NAME__", with: title))
        <script nonce="\(nonce)">const setup = \(json.replacingOccurrences(of: "<", with: "\\u003c"));\(script)</script>
        </body>
        </html>
        """
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let css = """

    * { box-sizing: border-box; }
    html, body { height: 100%; margin: 0; overflow: hidden; background: #000; color: #fff; }
    body {
      display: flex; flex-direction: column; font: 13px/1.4 -apple-system, system-ui, sans-serif;
      -webkit-font-smoothing: antialiased; user-select: none; -webkit-user-select: none; cursor: default;
      --mark: color-mix(in srgb, var(--accent) 82%, #fff);
    }
    button { font: inherit; color: inherit; border: 0; background: none; padding: 0; }
    svg { display: block; flex: none; }
    [hidden] { display: none !important; }
    :focus { outline: none; }
    :focus-visible { outline: 2px solid var(--mark); outline-offset: 2px; }
    .time { font-variant-numeric: tabular-nums; white-space: nowrap; }

    #stage { position: relative; flex: 1; min-height: 0; overflow: hidden; }
    #video { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: contain; }
    #frames { position: absolute; width: 2px; height: 2px; opacity: .01; pointer-events: none; }
    .scrim, .over { position: absolute; left: 0; right: 0; transition: opacity .2s; }
    .scrim { pointer-events: none; }
    #scrimTop { top: 0; height: 96px; background: linear-gradient(rgba(0,0,0,.72), transparent); }
    #scrimBottom { bottom: 0; height: 132px; background: linear-gradient(transparent, rgba(0,0,0,.84)); }
    #top { top: 12px; padding: 0 14px 0 20px; display: flex; align-items: flex-start; gap: 4px; }
    #title { flex: 1; min-width: 0; padding-top: 1px; }
    #title b { display: block; font-size: 14px; font-weight: 600; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    #title span { color: rgba(255,255,255,.74); font-size: 12px; font-variant-numeric: tabular-nums; }
    .icon {
      width: 32px; height: 32px; border-radius: 8px; display: grid; place-items: center; flex: none;
      transition: background .12s, transform .12s;
    }
    .icon:hover, .speed:hover { background: rgba(255,255,255,.18); }
    .speed[aria-expanded=true] { background: rgba(255,255,255,.24); }
    .icon:active, #play:active { transform: scale(.94); }
    .icon[aria-pressed=true] { background: rgba(255,255,255,.24); }
    #middle {
      left: 50%; right: auto; top: 50%; transform: translate(-50%, -50%); display: flex; align-items: center; gap: 28px;
    }
    #middle .icon { width: 46px; height: 46px; border-radius: 50%; }
    #play {
      position: relative; width: 68px; height: 68px; border-radius: 50%; display: grid; place-items: center;
      background: rgba(0,0,0,.5); box-shadow: inset 0 0 0 .5px rgba(255,255,255,.3); transition: background .12s, transform .12s;
    }
    #play:hover { background: rgba(0,0,0,.68); }
    body.busy #play::after {
      content: ""; position: absolute; inset: -5px; border-radius: 50%; border: 2.5px solid transparent; border-top-color: #fff;
      animation: turn .8s linear infinite;
    }
    @keyframes turn { to { transform: rotate(1turn); } }
    .pause, .muted, body.playing .plays { display: none; }
    body.playing .pause, body.silent .muted { display: block; }
    body.silent .sound { display: none; }

    #bottom { bottom: 12px; padding: 0 14px 0 20px; display: flex; align-items: center; gap: 12px; font-size: 12px; font-weight: 500; }
    #tools { display: flex; align-items: center; gap: 2px; }
    #scrub, #volume { position: relative; height: 24px; border-radius: 6px; touch-action: none; }
    #scrub { flex: 1; min-width: 40px; }
    .rail, .fill, .loaded { position: absolute; left: 0; top: 50%; height: 4px; margin-top: -2px; border-radius: 2px; transition: height .12s, margin .12s; }
    .rail { right: 0; background: rgba(255,255,255,.26); }
    .loaded { background: rgba(255,255,255,.24); }
    .fill { background: #fff; }
    #scrub:hover :is(.rail, .fill, .loaded), #scrub.held :is(.rail, .fill, .loaded) { height: 6px; margin-top: -3px; }
    .knob { position: absolute; top: 50%; width: 12px; height: 12px; margin: -6px 0 0 -6px; border-radius: 50%; background: #fff; transform: scale(0); transition: transform .12s; }
    #scrub:is(:hover, :focus-visible, .held) .knob { transform: none; }
    #volume { width: 0; opacity: 0; overflow: hidden; transition: width .16s, opacity .16s, margin .16s; }
    #sound:is(:hover, :focus-within, .held) #volume { width: 64px; opacity: 1; margin-right: 8px; }
    #sound { display: flex; align-items: center; }
    .speed { height: 28px; min-width: 40px; padding: 0 7px; border-radius: 7px; font-weight: 600; font-size: 12px; font-variant-numeric: tabular-nums; }
    #peek {
      position: absolute; bottom: 32px; width: 176px; margin-left: -88px; text-align: center; font-weight: 600; font-size: 12px;
      opacity: 0; pointer-events: none; transition: opacity .12s;
    }
    #peek.shown { opacity: 1; }
    #peek canvas { display: block; max-width: 100%; margin: 0 auto 6px; border-radius: 7px; background: #111; box-shadow: 0 0 0 .5px rgba(255,255,255,.35), 0 6px 18px rgba(0,0,0,.45); }
    #edge { position: absolute; left: 0; bottom: 0; height: 3px; width: 0; background: #fff; opacity: 0; transition: opacity .2s; }

    #caption { position: absolute; left: 0; right: 0; bottom: 26px; display: flex; justify-content: center; pointer-events: none; transition: bottom .2s; }
    #caption span {
      max-width: min(86%, 46em); padding: 4px 11px; border-radius: 6px; background: rgba(0,0,0,.74); white-space: pre-line; text-align: center;
      font-size: clamp(14px, 2.3vw, 26px); font-weight: 500; line-height: 1.34;
    }
    #hud {
      position: absolute; left: 50%; top: 18px; max-width: 60%; transform: translate(-50%, -5px); padding: 6px 13px; border-radius: 99px;
      background: rgba(0,0,0,.78); box-shadow: inset 0 0 0 .5px rgba(255,255,255,.2); font-weight: 600; font-size: 12.5px;
      opacity: 0; pointer-events: none; transition: .16s; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
    }
    #hud.shown { opacity: 1; transform: translate(-50%, 0); }
    #menu {
      position: absolute; right: 14px; bottom: 54px; min-width: 180px; max-width: 320px; max-height: 60%; overflow-y: auto; padding: 5px; border-radius: 11px;
      background: #26262a; box-shadow: 0 10px 30px rgba(0,0,0,.45), 0 0 0 .5px rgba(255,255,255,.14);
    }
    #menu p { margin: 5px 10px 3px; font-size: 11.5px; color: rgba(255,255,255,.6); }
    #menu button { display: flex; align-items: center; gap: 8px; width: 100%; padding: 6px 10px; border-radius: 7px; text-align: left; }
    #menu button:hover, #menu button:focus-visible { background: rgba(255,255,255,.1); }
    #menu button::before { content: ""; width: 6px; height: 6px; border-radius: 50%; flex: none; }
    #menu button[aria-checked=true]::before { background: var(--mark); }

    #speeds {
      position: absolute; bottom: 54px; width: 268px; max-width: calc(100% - 28px); padding: 11px 15px 10px; border-radius: 14px;
      background: #26262a; box-shadow: 0 10px 30px rgba(0,0,0,.45), 0 0 0 .5px rgba(255,255,255,.14); transition: opacity .14s, transform .14s;
    }
    #speeds.shut { opacity: 0; transform: translateY(4px); pointer-events: none; visibility: hidden; transition: opacity .14s, transform .14s, visibility 0s .14s; }
    body.film #speeds { bottom: 12px; }
    #speeds header { display: flex; align-items: baseline; justify-content: space-between; }
    #speeds header b { font-size: 20px; font-weight: 600; letter-spacing: -.01em; line-height: 1.4; font-variant-numeric: tabular-nums; }
    #speeds header button { font-size: 12px; font-weight: 500; color: rgba(255,255,255,.7); transition: opacity .14s; }
    #speeds header button:hover { color: #fff; }
    #speeds header button:disabled { opacity: 0; }
    /* Everything on the slider is placed between the middles of its round ends. */
    #slide { position: relative; height: 28px; margin-top: 6px; padding: 0 10px; border-radius: 8px; touch-action: none; }
    #slide i { position: absolute; }
    #slide .all, #slide .part { left: 0; top: 9px; height: 10px; border-radius: 5px; }
    #slide .all { right: 0; background: rgba(255,255,255,.16); }
    #slide .part { width: calc(10px + (100% - 20px) * var(--at)); background: #fff; }
    #slide .dot { left: calc(10px + (100% - 20px) * var(--dot)); top: 13px; width: 2px; height: 2px; margin-left: -1px; border-radius: 50%; background: rgba(255,255,255,.4); }
    #slide .dot.named { top: 12px; width: 4px; height: 4px; margin-left: -2px; background: rgba(255,255,255,.5); }
    #slide .grab {
      left: calc((100% - 20px) * var(--at)); top: 4px; width: 20px; height: 20px; border-radius: 50%; background: #fff; box-shadow: 0 0 0 3px #26262a;
    }
    /* It has the focus once the card is open, which only needs showing to someone using keys. */
    #slide:focus-visible { outline: none; }
    #slide.keys:focus-visible .grab { outline: 2px solid var(--mark); outline-offset: 3px; }
    #names { position: relative; height: 18px; margin: 0 10px; font-size: 11px; font-weight: 500; font-variant-numeric: tabular-nums; }
    #names button { position: absolute; left: calc(100% * var(--dot)); transform: translateX(-50%); padding: 1px 6px; color: rgba(255,255,255,.62); }
    #names button:hover, #names button.on { color: #fff; }
    #names button.on { font-weight: 650; }

    body.idle #stage { cursor: none; }
    body.idle .over, body.idle .scrim { opacity: 0; pointer-events: none; }
    body.idle:not(.film) #edge { opacity: .85; }
    body:not(.idle):not(.film) #caption { bottom: 68px; }
    body.film :is(#middle, #bottom, #scrimBottom, #edge) { display: none; }
    body.away #middle { display: none; }
    body.live :is(#scrub, #remaining, #film, #edge, #middle .icon) { display: none; }
    body.live #bottom { justify-content: space-between; }
    body.sound-only :is(#film, #pip) { display: none; }

    .notice { position: absolute; inset: 0; display: grid; place-content: center; justify-items: center; gap: 6px; padding: 40px; text-align: center; }
    .notice b { font-size: 17px; font-weight: 600; }
    .notice span { color: rgba(255,255,255,.72); max-width: 44ch; }
    .notice div { display: flex; flex-wrap: wrap; justify-content: center; gap: 8px; margin-top: 12px; }
    /* Solid, as WebKit puts a card of its own in a video that is in picture in picture. */
    #problem, #away { background: #000; }
    body.broken :is(#middle, #bottom, #film, #pip, #full, #edge, .scrim) { display: none; }

    /* The filmstrip */
    #panel { flex: none; height: 0; overflow: hidden; background: #161618; transition: height .26s cubic-bezier(.3, .8, .3, 1); }
    body.film #panel { height: 146px; box-shadow: 0 -.5px 0 rgba(255,255,255,.12); }
    #strip { position: relative; height: 56px; margin: 20px 32px 0; touch-action: none; }
    #strip > canvas { width: 100%; height: 100%; display: block; border-radius: 7px; background: #242427; }
    .shade { position: absolute; top: 0; bottom: 0; background: rgba(22,22,24,.76); pointer-events: none; }
    #before { left: 0; } #after { right: 0; }
    #chosen { position: absolute; top: -2px; bottom: -2px; border: solid var(--mark); border-width: 2px 0; pointer-events: none; }
    .grip { position: absolute; top: -2px; bottom: -2px; width: 12px; background: var(--mark); cursor: ew-resize; display: grid; place-items: center; touch-action: none; }
    .grip::before { content: ""; position: absolute; inset: 0 -6px; }
    .grip::after { content: ""; width: 2px; height: 16px; border-radius: 1px; background: rgba(0,0,0,.7); }
    #start { margin-left: -12px; border-radius: 7px 0 0 7px; } #end { border-radius: 0 7px 7px 0; }
    #head { position: absolute; top: -7px; bottom: -7px; width: 3px; margin-left: -1.5px; border-radius: 2px; background: #fff; box-shadow: 0 0 0 1px rgba(0,0,0,.6); pointer-events: none; }
    #row { display: grid; grid-template-columns: 1fr auto 1fr; align-items: center; gap: 12px; padding: 13px 20px 0; }
    #row > div { display: flex; align-items: center; gap: 2px; }
    #now { font-size: 20px; font-weight: 600; letter-spacing: -.01em; }
    #row #acts { justify-content: flex-end; gap: 8px; }
    .pill {
      height: 30px; padding: 0 12px; border-radius: 8px; display: inline-flex; align-items: center; gap: 7px; white-space: nowrap;
      font-size: 12.5px; font-weight: 550; font-variant-numeric: tabular-nums; background: rgba(255,255,255,.1); transition: background .12s, opacity .12s;
    }
    .pill:hover { background: rgba(255,255,255,.17); }
    .pill.main { background: #f2f2f4; color: #161618; }
    .pill.main:hover { background: #fff; }
    .pill:disabled { background: rgba(255,255,255,.06); color: rgba(255,255,255,.5); }

    @media (max-width: 620px) {
      #title span, .wide { display: none; }
      #middle { gap: 14px; }
      #strip { margin-inline: 24px; }
      #row { padding-inline: 12px; }
    }
    @media (max-height: 330px) { #middle .icon { display: none; } #play { width: 52px; height: 52px; } }
    @media (prefers-reduced-motion: reduce) { *, *::after { transition: none !important; animation-duration: 3s !important; } }
    """

    private static func stroke(_ path: String, _ size: Int = 18) -> String {
        "<svg width=\"\(size)\" height=\"\(size)\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" "
            + "stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\">\(path)</svg>"
    }

    private static func playing(_ size: Int) -> String {
        "<svg class=\"plays\" width=\"\(size)\" height=\"\(size)\" viewBox=\"0 0 24 24\" fill=\"currentColor\" aria-hidden=\"true\">"
            + "<path d=\"M7 4.2c0-1 1.1-1.6 2-1.1l12 7.7c.8.5.8 1.8 0 2.3L9 20.9c-.9.5-2-.1-2-1.1z\"/></svg>"
            + "<svg class=\"pause\" width=\"\(size)\" height=\"\(size)\" viewBox=\"0 0 24 24\" fill=\"currentColor\" aria-hidden=\"true\">"
            + "<rect x=\"5\" y=\"3.5\" width=\"5\" height=\"17\" rx=\"1.4\"/><rect x=\"14\" y=\"3.5\" width=\"5\" height=\"17\" rx=\"1.4\"/></svg>"
    }

    private static func skip(forward: Bool) -> String {
        "<svg width=\"28\" height=\"28\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.7\" stroke-linecap=\"round\" "
            + "stroke-linejoin=\"round\" aria-hidden=\"true\"><g\(forward ? " transform=\"matrix(-1 0 0 1 24 0)\"" : "")>"
            + "<path d=\"M8.2 4.9A8.500 8.500 0 1 1 3.700 11\"/><path d=\"M11 1.900 7.900 5l3.100 3\"/></g>"
            + "<text x=\"12\" y=\"15.600\" text-anchor=\"middle\" font-size=\"7.600\" font-weight=\"700\" fill=\"currentColor\" stroke=\"none\" "
            + "font-family=\"-apple-system, system-ui\">10</text></svg>"
    }

    private static let speaker = "<path d=\"M11 5 6 9H3v6h3l5 4z\" fill=\"currentColor\"/>"
    private static let sound = "<span class=\"sound\">" + stroke(speaker + "<path d=\"M15.500 8.500a5 5 0 0 1 0 7M18.500 5.500a9 9 0 0 1 0 13\"/>") + "</span>"
        + "<span class=\"muted\">" + stroke(speaker + "<path d=\"m16 9.500 5 5M21 9.500l-5 5\"/>") + "</span>"
    private static let film = stroke("<rect x=\"3\" y=\"4\" width=\"18\" height=\"16\" rx=\"2.500\"/><path d=\"M8 4v16M16 4v16M3 9.300h5M3 14.700h5M16 9.300h5M16 14.700h5\"/>")

    private static let body = """
    <main id="stage" tabindex="-1">
      <video id="video" playsinline preload="auto"></video>
      <div class="notice" id="away" hidden><b>Playing in picture in picture</b><div><button class="pill" data-do="pip">Bring it back</button></div></div>
      <div id="caption" aria-live="off"></div>
      <div class="scrim" id="scrimTop"></div><div class="scrim" id="scrimBottom"></div>
      <div class="notice" id="problem" hidden><b>Tuff can’t play this video</b><span id="why"></span><div id="ways"></div></div>
      <div class="over" id="top">
        <div id="title"><b>__NAME__</b><span id="facts"></span></div>
        <button class="icon" id="film" data-do="film" aria-pressed="false" title="Filmstrip (E)" aria-label="Filmstrip">\(film)</button>
        <button class="icon" id="save" data-do="download" title="Download video" aria-label="Download video">\(stroke("<path d=\"M12 4v11M7.500 11 12 15.500 16.500 11M5 20h14\"/>"))</button>
        <button class="icon" id="reveal" data-do="reveal" title="Show in Finder" aria-label="Show in Finder">\(stroke("<path d=\"M3 7.500A2.500 2.500 0 0 1 5.500 5H9l2.500 2.500h7A2.500 2.500 0 0 1 21 10v7a2.500 2.500 0 0 1-2.500 2.500h-13A2.500 2.500 0 0 1 3 17z\"/>"))</button>
        <button class="icon" id="pip" data-do="pip" title="Picture in picture (P)" aria-label="Picture in picture">\(stroke("<path d=\"M21 10V7a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v10a2 2 0 0 0 2 2h4\"/><rect x=\"12.500\" y=\"13\" width=\"9\" height=\"6.500\" rx=\"1.500\" fill=\"currentColor\"/>"))</button>
        <button class="icon" id="full" data-do="full" title="Full screen (F)" aria-label="Full screen">\(stroke("<path d=\"M14 4h6v6M10 20H4v-6M20 4l-6.500 6.500M4 20l6.500-6.500\"/>"))</button>
      </div>
      <div class="over" id="middle">
        <button class="icon" data-do="back" title="Back 10 seconds (←)" aria-label="Back 10 seconds">\(skip(forward: false))</button>
        <button id="play" data-do="play" title="Play or pause (Space)" aria-label="Play or pause">\(playing(27))</button>
        <button class="icon" data-do="forward" title="Forward 10 seconds (→)" aria-label="Forward 10 seconds">\(skip(forward: true))</button>
      </div>
      <div class="over" id="bottom">
        <span class="time" id="elapsed">0:00</span>
        <div id="scrub" role="slider" tabindex="0" aria-label="Position" aria-valuemin="0">
          <div class="rail"></div><div class="loaded"></div><div class="fill"></div><div class="knob"></div>
          <div id="peek"><canvas></canvas><span class="time"></span></div>
        </div>
        <span class="time" id="remaining"></span>
        <div id="tools">
          <div id="sound">
            <button class="icon" data-do="mute" title="Mute (M)" aria-label="Mute">\(sound)</button>
            <div id="volume" role="slider" tabindex="0" aria-label="Volume" aria-valuemin="0" aria-valuemax="100"><div class="rail"></div><div class="fill"></div></div>
          </div>
          <button class="icon" id="captions" data-do="captions" aria-pressed="false" title="Captions (C)" aria-label="Captions" hidden>\(stroke("<rect x=\"2.500\" y=\"5\" width=\"19\" height=\"14\" rx=\"3\"/><path d=\"M10.500 10.500a2 2 0 1 0 0 3M17 10.500a2 2 0 1 0 0 3\"/>"))</button>
          <button class="speed" data-do="rate" title="Playback speed" aria-label="Playback speed" aria-expanded="false">1×</button>
        </div>
      </div>
      <div id="edge"></div>
      <div id="menu" role="menu" hidden></div>
      <div id="speeds" class="shut" role="group" aria-label="Playback speed">
        <header><b></b><button id="normal" disabled>Reset</button></header>
        <div id="slide" role="slider" tabindex="0" aria-label="Playback speed" aria-valuemin="\(PlaybackSpeed.stops[0])" aria-valuemax="\(PlaybackSpeed.stops[PlaybackSpeed.stops.count - 1])"><i class="all"></i><i class="part"></i><i class="grab"></i></div>
        <div id="names"></div>
      </div>
      <div id="hud" role="status"></div>
    </main>
    <section id="panel" aria-label="Filmstrip" inert>
      <div id="strip">
        <canvas></canvas><div class="shade" id="before"></div><div class="shade" id="after"></div><div id="chosen"></div>
        <div class="grip" id="start" role="slider" tabindex="0" aria-label="Clip start" title="Start of the clip (I)"></div>
        <div class="grip" id="end" role="slider" tabindex="0" aria-label="Clip end" title="End of the clip (O)"></div>
        <div id="head"></div>
      </div>
      <div id="row">
        <div>
          <button class="icon" data-do="previous" title="Previous frame (,)" aria-label="Previous frame">\(stroke("<path d=\"M15.500 5.500 9 12l6.500 6.500M5.500 6v12\"/>"))</button>
          <button class="icon" data-do="play" title="Play or pause (Space)" aria-label="Play or pause">\(playing(20))</button>
          <button class="icon" data-do="next" title="Next frame (.)" aria-label="Next frame">\(stroke("<path d=\"M8.500 5.500 15 12l-6.500 6.500M18.500 6v12\"/>"))</button>
          <button class="icon wide" data-do="mute" title="Mute (M)" aria-label="Mute">\(sound)</button>
          <button class="speed wide" data-do="rate" title="Playback speed" aria-label="Playback speed" aria-expanded="false">1×</button>
        </div>
        <div class="time" id="now"></div>
        <div id="acts">
          <button class="pill" data-do="copy" title="Copy this frame as a picture" aria-label="Copy frame">\(stroke("<rect x=\"9\" y=\"9\" width=\"12\" height=\"12\" rx=\"2\"/><path d=\"M5 15H4a1.500 1.500 0 0 1-1.500-1.500v-9A1.500 1.500 0 0 1 4 3h9a1.500 1.500 0 0 1 1.500 1.500V5\"/>", 14))<span class="wide">Copy frame</span></button>
          <button class="pill main" id="clip" data-do="clip" disabled>\(stroke("<circle cx=\"6\" cy=\"6\" r=\"3\"/><circle cx=\"6\" cy=\"18\" r=\"3\"/><path d=\"M20 4 8.100 15.900M14.500 14.500 20 20M8.100 8.100 12 12\"/>", 14))<span></span></button>
        </div>
      </div>
    </section>
    """

    // A cue can outlast the ones after it, and SRT and VTT files can be out of order.
    // Index the latest end through each cue and the earliest start from it onward.
    static let captionLookup = #"""
    const captionLookup = (cues) => {
      const ends = new Float64Array(cues.length), starts = new Float64Array(cues.length);
      let end = -Infinity, start = Infinity;
      for (let i = 0; i < cues.length; i++) ends[i] = end = Math.max(end, cues[i][1]);
      for (let i = cues.length - 1; i >= 0; i--) starts[i] = start = Math.min(start, cues[i][0]);
      return (t) => {
        let low = 0, high = cues.length;
        while (low < high) {
          const mid = (low + high) >>> 1;
          if (ends[mid] <= t) low = mid + 1;
          else high = mid;
        }
        const lines = [];
        for (let i = low; i < cues.length && starts[i] <= t; i++) {
          const cue = cues[i];
          if (cue[0] <= t && t < cue[1]) lines.push(cue[2]);
        }
        return lines.join('\n');
      };
    };
    """#

    private static let script = #"""

    (() => {
      const el = (id) => document.getElementById(id), body = document.body, video = el('video'), speeds = el('speeds');
      const app = (type, more) => window.webkit.messageHandlers.tuffVideo.postMessage({ token: setup.token, type, ...more });
      const clamp = (v, low, high) => Math.min(high, Math.max(low, v));
      // Each speed and its place on the slider.
      const stops = \#(PlaybackSpeed.stops.map { [$0, PlaybackSpeed.place(of: $0)] }), named = \#(PlaybackSpeed.labelled);
      let info = {}, fps = 0, range = [0, 0], tracks = [], shownTrack = -1, holding = false, drawn = '';

      const length = () => isFinite(video.duration) && video.duration > 0 ? video.duration : info.duration || 0;
      const clock = (s) => {
        s = Math.max(0, Math.floor(s + 1e-6));
        const two = (n) => String(n).padStart(2, '0');
        return s >= 3600 ? `${Math.floor(s / 3600)}:${two(Math.floor(s / 60) % 60)}:${two(s % 60)}` : `${Math.floor(s / 60)}:${two(s % 60)}`;
      };
      // To the hundredth of a second, or finer where frames are closer together than that.
      const exact = (s) => {
        const digits = fps > 100 ? 3 : 2, unit = 10 ** digits, whole = Math.floor(Math.max(0, s) * unit + 1e-3);
        return `${clock(whole / unit)}.${String(whole % unit).padStart(digits, '0')}`;
      };
      let hudTimer;
      const say = (text, stay) => {
        clearTimeout(hudTimer);
        el('hud').classList.toggle('shown', !!text);
        if (text) el('hud').textContent = text;
        if (text && !stay) hudTimer = setTimeout(() => el('hud').classList.remove('shown'), 1400);
      };

      // ——— What shows ———
      const facts = () => {
        const parts = [];
        if (video.videoWidth) parts.push(`${video.videoWidth} × ${video.videoHeight}`);
        if (fps) parts.push(`${+fps.toFixed(2)} fps`);
        const mb = (info.size || setup.size) / 1e6;
        if (mb > 0) parts.push(mb < .1 ? `${Math.ceil(mb * 1000)} KB` : mb >= 1000 ? `${(mb / 1000).toFixed(1)} GB` : `${mb >= 10 ? Math.round(mb) : mb.toFixed(1)} MB`);
        el('facts').textContent = parts.join(', ');
      };
      const place = () => {
        const total = length(), at = video.currentTime, share = total ? clamp(at / total * 100, 0, 100) + '%' : '0%';
        document.querySelector('#scrub .fill').style.width = document.querySelector('#scrub .knob').style.left = el('edge').style.width = share;
        el('head').style.left = share;
        // The rest is text, which only changes now and then.
        // The filmstrip's time is when the frame that shows begins, so it moves a frame at a time.
        const filming = body.classList.contains('film'), text = filming ? exact(fps ? Math.floor((at + 1e-4) * fps) / fps : at) : clock(at);
        if (text === drawn) return;
        drawn = text;
        el('elapsed').textContent = clock(at);
        el('remaining').textContent = total ? '-' + clock(total - Math.floor(at)) : '';
        el('scrub').setAttribute('aria-valuemax', Math.round(total));
        el('scrub').setAttribute('aria-valuenow', Math.round(at));
        el('scrub').setAttribute('aria-valuetext', clock(at));
        if (filming) el('now').textContent = text;
      };
      const follow = () => { place(); if (!video.paused && !document.hidden) requestAnimationFrame(follow); };
      const loaded = () => {
        const total = length(), ranges = video.buffered;
        let end = 0;
        for (let i = 0; i < ranges.length; i++) if (ranges.start(i) <= video.currentTime + .1) end = Math.max(end, ranges.end(i));
        document.querySelector('.loaded').style.width = total ? clamp(end / total * 100, 0, 100) + '%' : '0';
      };

      let idleTimer;
      const wake = () => {
        body.classList.remove('idle');
        clearTimeout(idleTimer);
        if (!video.paused) idleTimer = setTimeout(rest, 2200);
      };
      const rest = () => { if (!video.paused && !holding && el('menu').hidden && speeds.classList.contains('shut') && !body.classList.contains('away')) body.classList.add('idle'); };

      // ——— Playing ———
      const play = () => video.play().catch(() => wake());
      const seek = (t) => { video.currentTime = clamp(t, 0, length() || 0); place(); };
      const step = (by) => {
        video.pause();
        const rate = fps || 30, end = length();
        // The middle of the frame, so rounding can't land on its neighbour.
        seek(Math.min((Math.floor(video.currentTime * rate + 1e-3) + by + .5) / rate, end ? end - .5 / rate : 0));
      };
      const setVolume = (v) => { video.volume = clamp(v, 0, 1); video.muted = video.volume === 0; };

      // ——— Frames from a second player, one at a time ———
      let frames, queue = Promise.resolve(), failed = false;
      const framePlayer = () => {
        if (frames) return frames;
        const v = document.createElement('video');
        v.id = 'frames'; v.muted = true; v.playsInline = true; v.preload = 'auto';
        if (setup.local) v.crossOrigin = 'anonymous';
        v.setAttribute('aria-hidden', 'true');
        v.disablePictureInPicture = true;
        frames = new Promise((done, no) => {
          v.addEventListener('loadeddata', () => done(v), { once: true });
          v.addEventListener('error', () => { failed = true; no(new Error('frames')); }, { once: true });
        });
        v.src = setup.src;
        el('stage').prepend(v);
        return frames;
      };
      const frameAt = async (t) => {
        const v = await framePlayer();
        const wait = (add, limit) => new Promise((go) => { const timer = setTimeout(go, limit); add(() => { clearTimeout(timer); go(); }); });
        const drawnYet = wait((go) => v.requestVideoFrameCallback ? v.requestVideoFrameCallback(go) : go(), 700);
        const arrived = wait((go) => v.addEventListener('seeked', go, { once: true }), 4000);
        v.currentTime = t;
        await arrived;
        await Promise.race([drawnYet, new Promise((go) => setTimeout(go, 40))]);
        return v;
      };
      // `wanted` is asked again just before the work: a frame nobody is waiting for is skipped.
      const withFrame = (t, wanted, use) => (queue = queue.then(async () => { if (wanted() && !failed) use(await frameAt(t)); }).catch(() => {}));

      const peek = el('peek'), peekCanvas = peek.querySelector('canvas');
      let peekAsked = 0, peekBusy = false, peekWant = null;
      const showPeek = (t) => {
        const wide = el('scrub').clientWidth, half = Math.min(88, wide / 2);
        peek.style.left = clamp(t / (length() || 1) * wide, half - 40, wide - half + 30) + 'px';
        peek.querySelector('span').textContent = clock(t);
        peek.classList.add('shown');
        peekWant = t;
        if (peekBusy || !video.videoWidth) return;
        peekBusy = true;
        const next = () => {
          const at = peekWant;
          peekAsked = at;
          withFrame(at, () => peekWant !== null, (v) => {
            const fit = Math.min(352 / v.videoWidth, 240 / v.videoHeight);
            peekCanvas.width = v.videoWidth * fit; peekCanvas.height = v.videoHeight * fit;
            peekCanvas.style.width = peekCanvas.width / 2 + 'px';
            peekCanvas.getContext('2d').drawImage(v, 0, 0, peekCanvas.width, peekCanvas.height);
          }).then(() => { if (peekWant !== null && Math.abs(peekWant - peekAsked) > .05) next(); else peekBusy = false; });
        };
        next();
      };
      const hidePeek = () => { peekWant = null; peek.classList.remove('shown'); };

      // ——— The filmstrip ———
      let stripRun = 0;
      const drawStrip = () => {
        const canvas = document.querySelector('#strip > canvas'), dpr = Math.min(2, devicePixelRatio || 1), run = ++stripRun, total = length();
        if (!total || !video.videoWidth || !canvas.clientWidth) return;
        const width = Math.round(canvas.clientWidth * dpr), height = Math.round(canvas.clientHeight * dpr);
        // What is there stays, stretched, until the new frames are in.
        const old = canvas.width > 1 ? Object.assign(document.createElement('canvas'), { width: canvas.width, height: canvas.height }) : null;
        if (old) old.getContext('2d').drawImage(canvas, 0, 0);
        canvas.width = width; canvas.height = height;
        const pen = canvas.getContext('2d');
        if (old) pen.drawImage(old, 0, 0, width, height);
        const shape = clamp(video.videoWidth / video.videoHeight, .56, 1.9), count = clamp(Math.round(width / (height * shape)), 4, 24), each = width / count;
        for (let i = 0; i < count; i++) {
          withFrame((i + .5) / count * total, () => run === stripRun && body.classList.contains('film'), (v) => {
            const cut = Math.min(v.videoWidth, v.videoHeight * each / height), tall = cut * height / each;
            pen.drawImage(v, (v.videoWidth - cut) / 2, (v.videoHeight - tall) / 2, cut, tall, Math.floor(i * each), 0, Math.ceil(each) + 1, height);
          });
        }
      };
      const showRange = () => {
        const total = length() || 1, [from, to] = range, a = from / total * 100, b = to / total * 100;
        el('before').style.width = a + '%'; el('after').style.width = 100 - b + '%';
        el('chosen').style.left = a + '%'; el('chosen').style.right = 100 - b + '%';
        el('start').style.left = a + '%'; el('end').style.left = b + '%';
        for (const [grip, t] of [[el('start'), from], [el('end'), to]]) {
          grip.setAttribute('aria-valuenow', Math.round(t)); grip.setAttribute('aria-valuemax', Math.round(total)); grip.setAttribute('aria-valuetext', clock(t));
        }
        const whole = from <= .01 && to >= total - .01, seconds = to - from, button = el('clip');
        button.disabled = whole || button.dataset.busy === '1';
        button.querySelector('span').textContent = whole ? 'Save clip' : `Save ${seconds < 10 ? seconds.toFixed(1) + ' s' : clock(seconds)} clip`;
        button.title = whole ? 'Drag the ends of the filmstrip to choose a part' : 'Save this part to a file of its own';
      };
      const setEnd = (which, t) => {
        const total = length(), least = Math.min(total, Math.max(.1, fps ? 2 / fps : .1));
        if (which === 0) range[0] = clamp(t, 0, range[1] - least); else range[1] = clamp(t, range[0] + least, total);
        showRange();
        seek(Math.min(range[which], total - .5 / (fps || 30)));
      };
      const film = (on) => {
        if (on && (!length() || !video.videoWidth || body.classList.contains('live'))) return;
        body.classList.toggle('film', on);
        el('panel').inert = !on;
        el('film').setAttribute('aria-pressed', on);
        drawn = '';
        place();
        closeSpeeds();
        if (on) { closeMenu(); showRange(); drawStrip(); } else stripRun++;
        wake();
      };

      // ——— Captions and sound tracks ———
      \#(captionLookup)
      // Tuff draws the words itself, above its controls.
      const words = () => {
        const track = tracks[shownTrack], t = video.currentTime;
        let text = '';
        if (track && track.cues) {
          track.lookup ??= captionLookup(track.cues);
          text = track.lookup(t);
        } else if (track && track.own.activeCues) text = [...track.own.activeCues].map((c) => c.getCueAsHTML ? c.getCueAsHTML().textContent : c.text || '').join('\n');
        const box = el('caption');
        if (box.dataset.text === text) return;
        box.dataset.text = text;
        box.replaceChildren();
        if (text.trim()) { const span = document.createElement('span'); span.textContent = text.trim(); box.append(span); }
      };
      const showTrack = (i) => {
        shownTrack = i;
        tracks.forEach((t, at) => { if (t.own) t.own.mode = at === i ? 'hidden' : 'disabled'; });
        el('captions').setAttribute('aria-pressed', i >= 0);
        words();
      };
      const sounds = () => [...(video.audioTracks || [])];
      const findTracks = () => {
        const own = [...video.textTracks].filter((t) => t.kind === 'subtitles' || t.kind === 'captions');
        const shown = tracks[shownTrack];
        tracks = [...(info.subtitles || []), ...own.map((t) => ({ own: t, label: t.label || t.language || 'Subtitles' }))];
        own.forEach((t) => { t.oncuechange = words; if (!shown || shown.own !== t) t.mode = 'disabled'; });
        el('captions').hidden = !tracks.length && sounds().length < 2;
      };
      const closeMenu = () => { el('menu').hidden = true; };

      // ——— Speed ———
      const slide = el('slide'), speedText = (r) => +r.toFixed(2) + '×';
      const placeOf = (rate) => {
        const last = named.length - 1, i = clamp(named.findIndex((r) => rate <= r) - 1, 0, last - 1);
        return rate >= named[last] ? 1 : clamp((i + (rate - named[i]) / (named[i + 1] - named[i])) / last, 0, 1);
      };
      const setSpeed = (rate) => { if (rate !== video.playbackRate) video.playbackRate = video.defaultPlaybackRate = rate; };
      // What a drag has got to, until the video is given it (`PlaybackSpeed.settling`).
      let chosen = null, choosing;
      const useChosen = () => {
        clearTimeout(choosing);
        if (chosen !== null) setSpeed(chosen);
        chosen = null;
      };
      const choose = (rate) => {
        if (rate === (chosen ?? video.playbackRate)) return;
        chosen = rate;
        clearTimeout(choosing);
        choosing = setTimeout(useChosen, \#(PlaybackSpeed.settling * 1000));
        showSpeed();
      };
      // The knob: with the pointer while it's held, else on a spring to its stop (`SpeedGlide`).
      const glide = { goal: 0, offset: 0, speed: 0, began: -1e9, drawing: false };
      const away = (t) => {
        if (t >= \#(SpeedGlide.duration)) return 0;
        const fade = \#(SpeedGlide.damping * SpeedGlide.frequency), turn = \#(SpeedGlide.frequency * (1 - SpeedGlide.damping * SpeedGlide.damping).squareRoot());
        return Math.exp(-fade * t) * (glide.offset * Math.cos(turn * t) + (glide.speed + fade * glide.offset) / turn * Math.sin(turn * t));
      };
      const glided = () => (performance.now() - glide.began) / 1000;
      const drawKnob = () => slide.style.setProperty('--at', clamp(glide.goal + away(glided()), 0, 1));
      const keepGliding = () => {
        drawKnob();
        glide.drawing = glided() < \#(SpeedGlide.duration);
        if (glide.drawing) requestAnimationFrame(keepGliding);
      };
      const sendKnob = (goal, thrown = 0) => {
        const t = glided(), left = away(t), going = (away(t + .001) - left) / .001;
        const still = speeds.classList.contains('shut') || matchMedia('(prefers-reduced-motion: reduce)').matches;
        glide.offset = still ? 0 : glide.goal + left - goal;
        glide.speed = still ? 0 : going + clamp(thrown, -\#(SpeedGlide.topSpeed), \#(SpeedGlide.topSpeed));
        glide.goal = goal;
        glide.began = still ? -1e9 : performance.now();
        if (!glide.drawing) keepGliding();
      };
      const stepSpeed = (by) => {
        const now = video.playbackRate, all = stops.map((s) => s[0]);
        setSpeed(by > 0 ? all.find((r) => r > now + .01) || Math.max(now, all[all.length - 1]) : all.findLast((r) => r < now - .01) || Math.min(now, all[0]));
      };
      const showSpeed = () => {
        const rate = chosen ?? video.playbackRate, text = speedText(rate);
        document.querySelectorAll('.speed').forEach((b) => { b.textContent = text; });
        speeds.querySelector('b').textContent = text;
        el('normal').disabled = rate === 1;
        for (const b of el('names').children) b.classList.toggle('on', +b.dataset.rate === rate);
        slide.setAttribute('aria-valuenow', rate);
        slide.setAttribute('aria-valuetext', text);
        // While it's held, the knob is where the finger is.
        if (!slide.classList.contains('held') && glide.goal !== placeOf(rate)) sendKnob(placeOf(rate));
      };
      const closeSpeeds = () => {
        if (speeds.contains(document.activeElement)) document.activeElement.blur();
        speeds.classList.add('shut');
        document.querySelectorAll('.speed').forEach((b) => b.setAttribute('aria-expanded', false));
        wake();
      };
      const openSpeeds = () => {
        closeMenu();
        // Over the button that was used: there is one under the picture and one beside the filmstrip.
        const button = [...document.querySelectorAll('.speed')].find((b) => b.getClientRects().length && !b.closest('[inert]') && !!b.closest('#panel') === body.classList.contains('film'));
        if (!button) return;
        const stage = el('stage').clientWidth, r = button.getBoundingClientRect(), wide = speeds.offsetWidth;
        speeds.style.left = clamp(r.left + r.width / 2 - wide / 2, 14, Math.max(14, stage - wide - 14)) + 'px';
        speeds.classList.remove('shut');
        button.setAttribute('aria-expanded', true);
        slide.focus({ preventScroll: true });
      };
      for (const [rate, place] of stops) {
        const dot = document.createElement('i'), name = named.includes(rate);
        dot.className = name ? 'dot named' : 'dot';
        dot.style.setProperty('--dot', place);
        slide.insertBefore(dot, slide.querySelector('.part'));
        if (!name) continue;
        const b = document.createElement('button');
        b.textContent = speedText(rate); b.dataset.rate = rate; b.tabIndex = -1;
        b.style.setProperty('--dot', place);
        b.onclick = () => setSpeed(rate);
        el('names').append(b);
      }
      el('normal').onclick = () => { setSpeed(1); slide.focus({ preventScroll: true }); };
      showSpeed();
      const captions = () => {
        if (!el('menu').hidden) return closeMenu();
        if (tracks.length === 1 && sounds().length < 2) return showTrack(shownTrack === 0 ? -1 : 0);
        const menu = el('menu');
        menu.replaceChildren();
        const group = (name, items) => {
          const head = document.createElement('p');
          head.textContent = name;
          menu.append(head);
          for (const [label, on, pick] of items) {
            const b = document.createElement('button');
            b.setAttribute('role', 'menuitemradio'); b.setAttribute('aria-checked', on);
            b.textContent = label;
            b.onclick = (e) => { e.stopPropagation(); pick(); closeMenu(); };
            menu.append(b);
          }
        };
        if (tracks.length) group('Captions', [['Off', shownTrack < 0, () => showTrack(-1)], ...tracks.map((t, i) => [t.label, i === shownTrack, () => showTrack(i)])]);
        const spoken = sounds(), language = (code) => { try { return new Intl.DisplayNames(undefined, { type: 'language' }).of(code); } catch { return ''; } };
        if (spoken.length > 1) group('Sound', spoken.map((t, i) => [t.label || (t.language && t.language !== 'und' && language(t.language)) || `Track ${i + 1}`, t.enabled, () => spoken.forEach((o) => { o.enabled = o === t; })]));
        menu.hidden = false;
      };

      // ——— What the buttons do ———
      const inPiP = () => document.pictureInPictureElement === video || video.webkitPresentationMode === 'picture-in-picture';
      const actions = {
        play: () => video.paused ? play() : video.pause(),
        back: () => { seek(video.currentTime - 10); say('-10 seconds'); },
        forward: () => { seek(video.currentTime + 10); say('+10 seconds'); },
        previous: () => step(-1), next: () => step(1),
        mute: () => { if (video.muted && video.volume === 0) video.volume = .5; video.muted = !video.muted; say(video.muted ? 'Muted' : 'Sound on'); },
        captions, film: () => film(!body.classList.contains('film')),
        rate: () => speeds.classList.contains('shut') ? openSpeeds() : closeSpeeds(),
        pip: async () => {
          try { if (inPiP()) await document.exitPictureInPicture(); else await video.requestPictureInPicture(); } catch { say('Picture in picture isn’t available'); }
        },
        full: () => document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen().catch(() => {}),
        download: async () => say(await app('download')),
        reveal: () => app('reveal'), open: () => app('open'),
        copy: async () => {
          try {
            const c = document.createElement('canvas');
            c.width = video.videoWidth; c.height = video.videoHeight;
            c.getContext('2d').drawImage(video, 0, 0);
            say(await app('copy', { png: c.toDataURL('image/png').split(',')[1] }));
          } catch { say('Couldn’t copy the frame'); }
        },
        clip: async () => {
          const button = el('clip');
          button.dataset.busy = '1';
          showRange();
          say('Saving clip…', true);
          try { say(await app('clip', { start: range[0], end: range[1] })); } catch { say('Couldn’t save the clip'); }
          button.dataset.busy = '';
          showRange();
        },
      };
      document.addEventListener('click', (e) => {
        const button = e.target.closest('[data-do]');
        if (button) {
          if (!button.disabled) actions[button.dataset.do]();
          // Space should go on playing and pausing after a click elsewhere.
          if (e.detail) button.blur();
          if (button.dataset.do !== 'rate' && !speeds.classList.contains('shut')) closeSpeeds();
        } else if (e.target.closest('#speeds')) {
          // Its own buttons have done what they do.
        } else if (!speeds.classList.contains('shut')) closeSpeeds();
        else if (!el('menu').hidden) closeMenu();
        else if (e.target.closest('#stage') && !e.target.closest('#scrub, #volume, .notice') && !body.classList.contains('broken')) actions.play();
        wake();
      });
      el('stage').addEventListener('dblclick', (e) => { if (!e.target.closest('button, #scrub, #volume, #menu, #speeds, .notice')) actions.full(); });

      const drag = (target, move, box = target) => {
        const at = (e) => { const r = box.getBoundingClientRect(); return clamp((e.clientX - r.left) / r.width, 0, 1); };
        target.addEventListener('pointerdown', (e) => {
          if (e.button) return;
          e.preventDefault(); e.stopPropagation();
          target.setPointerCapture(e.pointerId);
          holding = true;
          target.classList.add('held');
          move(at(e));
          const go = (e) => move(at(e));
          const stop = () => {
            holding = false;
            target.classList.remove('held');
            target.removeEventListener('pointermove', go);
            target.removeEventListener('lostpointercapture', stop);
            wake();
          };
          target.addEventListener('pointermove', go);
          target.addEventListener('lostpointercapture', stop);
        });
        return at;
      };
      const scrub = el('scrub'), along = drag(scrub, (x) => seek(x * length()));
      scrub.addEventListener('pointermove', (e) => { if (length()) showPeek(along(e) * length()); });
      scrub.addEventListener('pointerleave', hidePeek);
      drag(el('strip'), (x) => seek(x * length()));
      drag(el('start'), (x) => setEnd(0, x * length()), el('strip'));
      drag(el('end'), (x) => setEnd(1, x * length()), el('strip'));
      drag(el('volume'), setVolume);
      drag(slide, () => {});
      // Where the pointer has just been, for how fast it was going when it let go.
      let trail = [];
      const slideTo = (e, pressed) => {
        const r = slide.getBoundingClientRect(), at = clamp((e.clientX - r.left - 10) / (r.width - 20), 0, 1), now = performance.now();
        trail = pressed ? [] : trail.filter((p) => now - p.now < 80);
        trail.push({ now, at });
        if (pressed) sendKnob(at);
        else { glide.goal = at; drawKnob(); }
        choose(stops.reduce((a, b) => Math.abs(b[1] - at) < Math.abs(a[1] - at) ? b : a)[0]);
      };
      slide.addEventListener('pointerdown', (e) => { if (!e.button) { slide.focus({ preventScroll: true }); slideTo(e, true); } });
      slide.addEventListener('pointermove', (e) => { if (slide.classList.contains('held')) slideTo(e); });
      slide.addEventListener('lostpointercapture', () => {
        const first = trail[0], last = trail[trail.length - 1];
        const moving = last && last.now > first.now && performance.now() - last.now < \#(SpeedGlide.pause * 1000);
        slide.classList.remove('held');
        useChosen();
        sendKnob(placeOf(video.playbackRate), moving ? (last.at - first.at) / (last.now - first.now) * 1000 : 0);
        showSpeed();
      });

      addEventListener('pointermove', wake);
      addEventListener('pointerdown', () => slide.classList.remove('keys'), true);
      document.documentElement.addEventListener('pointerleave', () => { if (!holding) rest(); });
      addEventListener('focusin', wake);
      addEventListener('keydown', (e) => {
        if (e.metaKey || e.ctrlKey || e.altKey || body.classList.contains('broken')) return;
        slide.classList.add('keys');
        const on = document.activeElement, by = e.key === 'ArrowLeft' ? -1 : e.key === 'ArrowRight' ? 1 : 0;
        const filming = body.classList.contains('film');
        if (e.key === ' ' && on.closest('button')) return;
        if (by && (on === el('start') || on === el('end'))) {
          const which = on === el('start') ? 0 : 1;
          setEnd(which, range[which] + by * (e.shiftKey ? 1 : 1 / (fps || 30)));
        } else if (on === slide && (by || e.key === 'ArrowUp' || e.key === 'ArrowDown')) stepSpeed(by || (e.key === 'ArrowUp' ? 1 : -1));
        else if (by && on === el('volume')) setVolume(video.volume + by * .1);
        else if (by) actions[by < 0 ? 'back' : 'forward']();
        else if (e.key === 'ArrowUp' || e.key === 'ArrowDown') { setVolume(video.volume + (e.key === 'ArrowUp' ? .1 : -.1)); say(`Volume ${Math.round(video.volume * 100)}%`); }
        else if (e.key === 'Escape') { if (!el('menu').hidden) closeMenu(); else if (!speeds.classList.contains('shut')) closeSpeeds(); else if (filming) film(false); else return; }
        else {
          const key = e.key.toLowerCase();
          if (filming && (key === 'i' || key === 'o')) setEnd(key === 'i' ? 0 : 1, video.currentTime);
          else {
            const name = { ' ': 'play', k: 'play', m: 'mute', f: 'full', p: 'pip', e: 'film', c: 'captions', ',': 'previous', '.': 'next' }[key];
            if (!name || (name === 'captions' && el('captions').hidden)) return;
            actions[name]();
          }
        }
        e.preventDefault();
        wake();
      });

      // ——— What the video says ———
      const on = (names, run) => names.split(' ').forEach((name) => video.addEventListener(name, run));
      let busyTimer;
      const busy = (yes) => { clearTimeout(busyTimer); if (yes) busyTimer = setTimeout(() => body.classList.add('busy'), 350); else body.classList.remove('busy'); };
      on('play', () => { body.classList.add('playing'); follow(); wake(); });
      on('pause ended', () => { body.classList.remove('playing'); wake(); place(); });
      on('waiting', () => busy(true));
      on('playing canplay seeked error', () => busy(false));
      on('timeupdate seeked', () => { place(); words(); });
      on('progress timeupdate', loaded);
      on('volumechange', () => {
        const v = video.muted ? 0 : video.volume;
        body.classList.toggle('silent', v === 0);
        document.querySelector('#volume .fill').style.width = v * 100 + '%';
        el('volume').setAttribute('aria-valuenow', Math.round(v * 100));
      });
      on('ratechange', showSpeed);
      // A stream says how big its picture is after the rest (`resize`).
      on('loadedmetadata durationchange resize', () => {
        const live = !length() && video.duration === Infinity;
        body.classList.toggle('live', live);
        body.classList.toggle('sound-only', !video.videoWidth);
        if (live) el('elapsed').textContent = 'Live';
        if (range[1] === 0 || range[1] > length()) range = [0, length()];
        facts(); place(); findTracks(); loaded(); showRange();
      });
      on('loadedmetadata', findTracks);
      video.textTracks.addEventListener && video.textTracks.addEventListener('addtrack', findTracks);
      const pipChanged = () => { el('away').hidden = !inPiP(); body.classList.toggle('away', inPiP()); wake(); };
      on('enterpictureinpicture leavepictureinpicture webkitpresentationmodechanged', pipChanged);
      on('error', () => trouble(setup.local ? 'The file is damaged, or macOS can’t play what’s in it.' : 'This kind of video doesn’t play here, or the site stopped sending it.'));
      const trouble = (why) => {
        film(false);
        body.classList.add('broken');
        el('why').textContent = why;
        const ways = el('ways');
        ways.replaceChildren();
        const way = (label, name) => { const b = document.createElement('button'); b.className = 'pill'; b.dataset.do = name; b.textContent = label; ways.append(b); };
        if (setup.local) { if (info.app) way(`Open in ${info.app}`, 'open'); way('Show in Finder', 'reveal'); } else way('Download video', 'download');
        el('problem').hidden = false;
        wake();
      };
      // The frame rate, from the frames themselves, when the file couldn't say.
      const measure = () => {
        if (fps || !video.requestVideoFrameCallback) return;
        const gaps = [];
        let last;
        const look = (_, frame) => {
          if (last !== undefined && frame.presentedFrames === last.presentedFrames + 1 && frame.mediaTime > last.mediaTime) gaps.push(frame.mediaTime - last.mediaTime);
          last = frame;
          if (gaps.length < 24) return video.requestVideoFrameCallback(look);
          const rate = 1 / (gaps.reduce((a, b) => a + b) / gaps.length);
          fps = [24000 / 1001, 24, 25, 30000 / 1001, 30, 50, 60000 / 1001, 60, 120].find((r) => Math.abs(r - rate) / rate < .0008) || Math.round(rate * 100) / 100;
          facts();
        };
        video.requestVideoFrameCallback(look);
      };
      let resizeTimer;
      new ResizeObserver(() => { clearTimeout(resizeTimer); resizeTimer = setTimeout(() => { if (body.classList.contains('film')) drawStrip(); }, 220); }).observe(el('strip'));
      document.addEventListener('visibilitychange', () => { if (!document.hidden) follow(); });

      el('save').hidden = setup.local;
      el('reveal').hidden = !setup.local;
      facts(); place(); busy(true);
      if (setup.local) video.crossOrigin = 'anonymous';
      app('info').then((found) => {
        info = found || {};
        fps = info.fps || 0;
        el('clip').hidden = !info.clips;
        facts(); findTracks();
        if (info.problem) { busy(false); return trouble(info.problem); }
        video.src = setup.src;
        measure();
        if (info.note) setTimeout(() => say(info.note), 600);
        // A tab opened behind the one you are on waits to be looked at.
        if (setup.autoplay) {
          if (!document.hidden) play();
          else document.addEventListener('visibilitychange', () => play(), { once: true });
        }
      }).catch(() => trouble('Reload the page to try again.'));
    })();
    """#
}
