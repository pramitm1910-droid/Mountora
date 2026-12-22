"use strict";

(() => {
  const journey = document.querySelector(".journey");
  const stage = journey.querySelector(".opening");
  const art = stage.querySelector(".hardware");
  const type = stage.querySelector(".hero-type");
  const caption = stage.querySelector(".cable-caption");
  const finder = stage.querySelector(".finder-desktop");
  const screenEntry = stage.querySelector(".screen-entry");
  const explore = stage.querySelector(".open-finder");
  const headerEntry = document.querySelector(".try-finder");
  let entry = explore;
  const exit = finder.querySelector(".disconnect");
  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");
  const staticView = matchMedia("(prefers-reduced-motion: reduce), (max-height:639px)");
  // Inner glass corners in the 1536 × 1024 studio image, clockwise from top left.
  const screen = [[401/1536,71/1024], [1217/1536,65/1024], [1238/1536,551/1024], [432/1536,605/1024]];
  // An inner rectangle that stays within the angled glass on every viewport.
  const glassWidth = (1217 - 432) / 1536;
  const glassHeight = (551 - 71) / 1024;
  const glassX = (1217 + 432) / (2 * 1536);
  const glassY = (551 + 71) / (2 * 1024);
  const clamp = n => Math.max(0, Math.min(1, n));
  const mix = (a, b, t) => a + (b - a) * t;
  function ramp(p, start, end) {
    const t = clamp((p - start) / (end - start));
    return t * t * (3 - 2 * t);
  }
  let frame = 0;
  let manual = false;
  let geometry;
  let lastProgress;

  function measure() {
    // Read layout coordinates before applying the camera transform.
    geometry = {
      width:stage.clientWidth, height:stage.clientHeight,
      x:art.offsetLeft, y:art.offsetTop,
      w:art.offsetWidth, h:art.offsetHeight,
      fw:finder.offsetWidth, fh:finder.offsetHeight
    };
  }

  function paint(p) {
    if (p === lastProgress) return;
    lastProgress = p;
    const g = geometry;
    const dark = ramp(p, .44, .78);
    const copy = 1 - ramp(p, .045, .23);
    stage.style.setProperty("--graphite", dark);
    type.style.opacity = copy;
    type.inert = copy < .15;
    stage.style.setProperty("--trace", .06 - ramp(p,.14,.56) * 1.06);
    stage.style.setProperty("--glint", ramp(p,.13,.22) * (1-ramp(p,.53,.59)));
    caption.style.opacity = ramp(p,.23,.32) * (1-ramp(p,.48,.56));
    const along = ramp(p,.06,.40);
    const aim = ramp(p,.45,.83);
    const push = ramp(p,.58,.95);
    const cover = Math.max(g.width / (glassWidth*g.w), g.height / (glassHeight*g.h));
    // Track the two plugs, then pass through the laptop display.
    const portrait = g.width <= 760;
    const scale = mix(1 + (portrait ? 1.08 : 1.48)*along, cover*1.12, push);
    const cableX = g.width*(portrait ? .47 : .62) - g.x - g.w*.255*scale;
    const cableY = g.height*(portrait ? .39 : .52) - g.y - g.h*.81*scale;
    const tx = mix(cableX*along, g.width*.5 - g.x - g.w*glassX*scale, aim);
    const ty = mix(cableY*along, g.height*.5 - g.y - g.h*glassY*scale, aim);
    stage.style.setProperty("--travel", along);
    art.style.transform = `translate(${tx}px,${ty}px) scale(${scale})`;

    // Give the window a margin inside the glass while the camera is still outside it.
    const spanX = Math.min(.86, g.fw / (glassWidth*g.w*scale));
    const spanY = Math.min(.85, g.fh / (glassHeight*g.h*scale));
    const settle = ramp(p,.76,.94);
    const left = (g.width-g.fw)/2;
    const top = (g.height-g.fh)/2;
    const final = [[left,top], [left+g.fw,top], [left+g.fw,top+g.fh], [left,top+g.fh]];
    const corners = screen.map((_,i) => {
      const u = (1 + (i === 1 || i === 2 ? spanX : -spanX)) / 2;
      const v = (1 + (i >= 2 ? spanY : -spanY)) / 2;
      const [x,y] = [0,1].map(axis => mix(mix(screen[0][axis],screen[1][axis],u),mix(screen[3][axis],screen[2][axis],u),v));
      return [mix(g.x+tx+x*g.w*scale,final[i][0],settle),mix(g.y+ty+y*g.h*scale,final[i][1],settle)];
    });
    // Reflow once as the window separates from the laptop on portrait displays.
    const landscape = p < .67 && g.fw < 1.45*g.fh;
    stage.classList.toggle("on-glass", landscape);
    const projection = landscape
      ? projectScreen(corners, 920, 530)
      : projectScreen(corners, g.fw, g.fh);
    finder.style.transform = screenEntry.style.transform = projection;
    const interactive = p >= .95;
    if (!interactive && finder.contains(document.activeElement)) headerEntry.focus({preventScroll:true});
    finder.inert = !interactive;
    screenEntry.hidden = interactive;
  }

  function projectScreen([[x0,y0],[x1,y1],[x2,y2],[x3,y3]], width, height) {
    const dx1=x1-x2, dx2=x3-x2, dx3=x0-x1+x2-x3;
    const dy1=y1-y2, dy2=y3-y2, dy3=y0-y1+y2-y3;
    const determinant=dx1*dy2-dx2*dy1;
    const u=(dx3*dy2-dx2*dy3)/determinant;
    const v=(dx1*dy3-dx3*dy1)/determinant;
    return `matrix3d(${(x1-x0+u*x1)/width},${(y1-y0+u*y1)/width},0,${u/width},${(x3-x0+v*x3)/height},${(y3-y0+v*y3)/height},0,${v/height},0,0,1,0,${x0},${y0},0,1)`;
  }

  function render() {
    frame = 0;
    if (staticView.matches) return;
    const box = journey.getBoundingClientRect();
    paint(clamp(-box.top / Math.max(1,box.height-geometry.height)));
  }
  function schedule() { if (!frame && !reducedMotion.matches) frame = requestAnimationFrame(render); }
  function showFinder(open) {
    if (staticView.matches) {
      manual = open;
      configure();
    } else {
      const top = scrollY + journey.getBoundingClientRect().top;
      window.scrollTo({top:open ? top+(journey.offsetHeight-stage.offsetHeight)*.96 : top, behavior:"instant"});
      render();
    }
    if (staticView.matches && open) stage.scrollIntoView({block:"start",behavior:"instant"});
    if (open) {
      const first = finder.querySelector(".finder-files button");
      (first || exit).focus({preventScroll:true});
    } else {
      entry.focus();
    }
  }
  for (const button of [explore, headerEntry]) {
    button.hidden = false;
    button.addEventListener("click", () => {
      entry = button;
      showFinder(true);
    });
  }
  screenEntry.addEventListener("click", () => explore.click());
  finder.addEventListener("keydown", event => {
    if (event.key === "Escape") showFinder(false);
  });
  exit.addEventListener("click", () => showFinder(false));
  function configure() {
    stage.classList.remove("on-glass");
    lastProgress = undefined;
    journey.classList.toggle("tracking", !staticView.matches);
    manual = manual && staticView.matches;
    journey.classList.toggle("manual-open", manual);
    for (const el of [art,type,stage,caption,finder]) el.removeAttribute("style");
    caption.hidden = staticView.matches;
    finder.hidden = false;
    screenEntry.hidden = manual;
    finder.inert = false;
    type.inert = manual;
    if (!manual) measure();
    if (staticView.matches && !manual) paint(0);
    render();
  }
  window.addEventListener("scroll",schedule,{passive:true});
  window.addEventListener("resize",configure);
  staticView.addEventListener("change",configure);
  configure();
})();
