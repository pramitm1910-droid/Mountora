"use strict";
(() => {
  const section = document.querySelector(".transfer");
  const stage = section.querySelector(".transfer-stage");
  const status = section.querySelector("#sample-status");
  const lead = section.querySelector("#lead");
  const pulse = section.querySelector(".pulse");
  const trail = section.querySelector(".stream");
  const length = lead.getTotalLength();
  // Sample the cable once. Frame updates only position the small light trail.
  const samples = Array.from({length:201}, (_,i) => lead.getPointAtLength(length*i/200));
  const sparks = section.querySelector(".sparks");
  const dots = Array.from({length:32}, (_,i) => {
    const dot = document.createElementNS(sparks.namespaceURI, "circle");
    dot.setAttribute("r", 1.4 + i%4);
    dot.setAttribute("fill", ["#fff6cc","#ccafff","#ff966c"][i%3]);
    sparks.append(dot);
    return dot;
  });
  const native = document.querySelector("#native");
  const intro = native.querySelector(".copy-intro");
  const visual = native.querySelector(".closeup");
  const folder = visual.querySelector(".folder-example");
  const screen = stage.querySelector(".window");
  const controls = stage.querySelector(".transfer-controls");
  const reduced = matchMedia("(prefers-reduced-motion:reduce)");
  const captions = [
    "Choose a photo in Android’s DCIM folder.",
    "A copy travels over USB to your Mac.",
    "Your Mac has a copy. The original stays on Android."
  ];
  const clamp = n => Math.max(0,Math.min(n,1));
  const smooth = n => n*n*(3-2*n);
  let previous, pending = 0;
  function paint(value) {
    if (previous === value) return;
    previous = value;
    const t = value/100;
    const copy = smooth(clamp((t-.22)/.62));
    const point = samples[Math.round(copy*200)];
    pulse.setAttribute("transform", "translate("+point.x+" "+point.y+")");
    sparks.style.opacity = Math.min(1,copy*12,(1-copy)*6);
    if (copy > 0 && copy < 1) dots.forEach((dot,i) => {
      const pos = samples[Math.max(0,Math.round(copy*200-i*1.9))];
      const spread = Math.sin(i*.1)*32;
      const theta = i*2.4 + t*8;
      dot.setAttribute("cx",pos.x + spread*Math.cos(theta));
      dot.setAttribute("cy",pos.y + spread*Math.sin(theta));
    });
    trail.style.strokeDashoffset = 19-copy*100;
    trail.style.opacity = pulse.style.opacity = copy > 0 && copy < 1 ? 1 : 0;
    stage.style.setProperty("--opening", smooth(clamp(t/.64)));
    stage.style.setProperty("--crossing", smooth(t));
    stage.style.setProperty("--turn", (4 - 7*smooth(t))+"deg");
    stage.style.setProperty("--hinge", (-86 + 1*smooth(t))+"deg");
    stage.style.setProperty("--arrival", smooth(clamp((t-.8)/.1)));
    const caption = captions[t<.22 ? 0 : t<.9 ? 1 : 2];
    if (status.textContent !== caption) status.textContent = caption;
  }
  let lastBlend, lastDescent, handoff;
  function blend(t) {
    if (lastBlend === t && (t === 0 || t === 1)) return;
    lastBlend = t;
    const ease = smooth(t);
    const fade = smooth(clamp(t/.45));
    intro.style.opacity = 1-fade;
    intro.style.transform = "translateY("+(-24*fade)+"px)";
    intro.inert = t >= .45;
    stage.style.setProperty("--reveal",smooth(clamp(t/.66)));
    stage.style.setProperty("--pullback",1+.28*(1-ease));
    stage.style.setProperty("--titles",smooth(clamp((t-.65)/.35)));
    controls.inert = t < .8;

    // Both stages are pinned here. Fit the outgoing folder into the projected
    // window, including the camera scale and the mobile layout's vertical shift.
    const dock = smooth(clamp(t/.68));
    const swap = smooth(clamp((t-.68)/.24));
    visual.style.opacity = 1-swap;
    screen.style.opacity = swap;
    if (t === 0 || t === 1) {
      visual.style.transform = "";
      return;
    }
    const target = screen.getBoundingClientRect();
    const frame = visual.offsetParent.getBoundingClientRect();
    const dx = target.left+target.width/2-frame.left-visual.offsetLeft-visual.offsetWidth/2;
    const dy = target.top+target.height/2-frame.top-visual.offsetTop-visual.offsetHeight/2;
    const sx = 1+dock*(target.width/folder.offsetWidth-1);
    const sy = 1+dock*(target.height/folder.offsetHeight-1);
    visual.style.transform = "translate3d("+dx*dock+"px,"+dy*dock+"px,0) scale("+sx+","+sy+") rotate("+dock*1+"deg)";
  }
  function render() {
    pending = 0;
    if (reduced.matches) return;
    const box = section.getBoundingClientRect();
    if (handoff === undefined) handoff = Math.max(0,-parseFloat(getComputedStyle(section).scrollMarginTop));
    const distance = box.height - stage.offsetHeight - handoff;
    // Lower the viewpoint continuously through the handoff and the copy.
    // The keyboard foreshortens as the horizon rises behind the screens.
    const descent = smooth(clamp((-box.top - handoff*.22)/(handoff*.78 + distance*.88)));
    if (descent !== lastDescent) {
      lastDescent = descent;
      stage.style.setProperty("--pitch", (48 + 31*descent)+"deg");
      stage.style.setProperty("--lift", (1-descent)*10+"%");
    }
    paint(distance > 0 ? 100 * clamp((-box.top-handoff)/distance) : 100);
    blend(handoff > 0 ? clamp(-box.top/handoff) : 1);
  }
  function schedule() {
    if (!reduced.matches && !pending) pending = requestAnimationFrame(render);
  }
  function configure() {
    section.classList.toggle("scrub",!reduced.matches);
    lastBlend = lastDescent = handoff = undefined;
    if (!reduced.matches) schedule();
    else {
      for (const element of [intro,visual,stage,screen]) element.removeAttribute("style");
      intro.inert = controls.inert = false;
      previous = undefined;
      paint(100);
    }
  }
  reduced.addEventListener("change",configure);
  window.addEventListener("scroll",schedule,{passive:true});
  window.addEventListener("resize",configure);
  configure();
})();
