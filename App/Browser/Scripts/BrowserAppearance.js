// Gives light-only sites a dark palette and leaves site-provided dark colors and media intact. Runs in its own
// content world at document start, in the main frame.
(() => {
  if (!['text/html','application/xhtml+xml'].includes(document.contentType)) return;
  const scheme = matchMedia('(prefers-color-scheme: dark)');
  const flag = 'data-fm-dark-page', ready = 'data-fm-appearance-ready', drawn = 'data-fm-drawing';
  const sheet = new CSSStyleSheet();
  // Paint the initial canvas dark even when document-start precedes <html>, <head> or <body>.
  // This is provisional, never a dark-mode claim on behalf of the site.
  sheet.replaceSync(`
    @media (prefers-color-scheme: dark) {
      :root:not([${ready}]) { color-scheme: dark; background-color: #161616 !important; }
      :root:not([${ready}]) > body { background-color: transparent !important; }
    }
    :root[${flag}] { filter: invert(1) hue-rotate(180deg) !important; }
    :root[${flag}="canvas"] { background-color: #fff !important; }
    :root[${flag}] :is(img, video, canvas, iframe, input[type=image], object, embed) {
      filter: invert(1) hue-rotate(180deg);
    }
    :root[${flag}] :is(video, iframe):fullscreen { filter: none; }
    :root[${flag}] img[${drawn}="turn"] { filter: none; }
    :root[${flag}] img[${drawn}="ground"] { background-color: #fff !important; }
  `);
  document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
  // Pictures keep their own colors on a darkened page. A drawing with a transparent ground would then be black on
  // black: line drawings turn with the page, other pictures that may be transparent get the light ground they had.
  const lines = /(?:\.svg(?:\.png)?(?:$|[?#])|^data:image\/svg)/i, seeThrough = /\.(?:png|gif|webp|avif)(?:$|[?#])|^data:image\/(?:png|gif|webp)/i;
  function judge(img) {
    if (img.localName !== 'img') return;
    const source = img.currentSrc || img.src || '', kind = lines.test(source) ? 'turn' : seeThrough.test(source) && onLight(img) ? 'ground' : '';
    if ((img.getAttribute(drawn) ?? '') === kind) return;
    if (kind) img.setAttribute(drawn, kind); else img.removeAttribute(drawn);
  }
  /** What the website painted behind a picture is light. */
  function onLight(img) {
    for (let node = img.parentElement, steps = 0; node && steps < 40; node = node.parentElement, steps++) {
      const style = getComputedStyle(node);
      if (style.backgroundImage && style.backgroundImage !== 'none') return false;
      const values = style.backgroundColor.match(/[\d.]+/g)?.map(Number);
      if (!values || values.length < 3 || (values.length > 3 && values[3] < .5)) continue;
      return values[0] * 2126 + values[1] * 7152 + values[2] * 722 > 1150000;
    }
    return true;
  }
  function judgeAll() {
    // HTMLCollection is live. Copying it and slicing still walks every image of a long feed.
    const images = document.images;
    for (let i = 0, count = Math.min(images?.length ?? 0, 1500); i < count; i++) {
      const image = images[i];
      if (image) judge(image);
    }
  }
  function install(root) {
    if (root.localName !== 'html') return;
    const prefersDark = color => {
      if (color === 'transparent') return undefined;
      const wide = /^color\((srgb|display-p3)\s+(.+)\)$/.exec(color);
      if (!wide && !color.startsWith('rgb')) return undefined;
      const values = (wide ? wide[2] : color).match(/-?[\d.]+/g)?.map(Number);
      if (!values || values.length < 3 || values[3] === 0) return undefined;
      return (values[0] * 2126 + values[1] * 7152 + values[2] * 722) * (wide ? 255 : 1) < 1150000;
    };
    let frame, observedBody;
    const theme = {attributes:true, attributeFilter:['class','style','data-theme','data-color-mode','data-bs-theme']};
    const observer = new MutationObserver(schedule);
    function update() {
      frame = undefined;
      const body = document.body;
      if (!body) return;
      if (body !== observedBody) {
        observer.disconnect(); observer.observe(root, {...theme, childList:true}); observer.observe(body, theme); observedBody = body;
      }
      // Inspect and decide in one callback, without painting between the two.
      // Our bootstrap must not be mistaken for an author's own dark palette.
      if (!root.hasAttribute(ready)) root.setAttribute(ready, '');
      root.removeAttribute(flag);
      if (!scheme.matches) return;
      const page = getComputedStyle(root), surfaceStyle = getComputedStyle(body);
      const canvas = prefersDark(page.backgroundColor), surface = prefersDark(surfaceStyle.backgroundColor);
      if ((surface ?? canvas) === true) return;
      if (surface === undefined && canvas === undefined) {
        const declared = [surfaceStyle.colorScheme, page.colorScheme,
          document.querySelector('meta[name="color-scheme" i]')?.content || ''];
        if (declared.some(value => value.split(/\s+/).includes('dark'))) return;
      }
      root.setAttribute(flag, canvas === undefined && surface === undefined ? 'canvas' : 'page');
      judgeAll();
    }
    function schedule() { if (frame === undefined) frame = requestAnimationFrame(update); }
    observer.observe(root, {...theme, childList:true});
    scheme.addEventListener('change', schedule);
    addEventListener('pageshow', schedule);
    document.addEventListener('DOMContentLoaded', schedule, {once:true});
    addEventListener('load', event => {
      if (event.target?.localName === 'img') { if (root.hasAttribute(flag)) judge(event.target); return; }
      if (event.target === document || event.target === window || event.target?.rel === 'stylesheet') schedule();
    }, true);
    update();
  }
  if (document.documentElement) install(document.documentElement);
  else {
    const firstElement = new MutationObserver(() => {
      if (document.documentElement) { firstElement.disconnect(); install(document.documentElement); }
    });
    firstElement.observe(document, {childList:true});
  }
})();
