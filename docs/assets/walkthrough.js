"use strict";
(() => {
  const section = document.querySelector("#native");
  const transfer = document.querySelector(".transfer");
  const reduced = matchMedia("(prefers-reduced-motion: reduce)");
  const steps = Array.from(section.querySelectorAll(".step"), (step, index) => {
    const heading = step.querySelector("h3");
    const button = document.createElement("button");
    button.type = "button";
    button.textContent = heading.textContent;
    button.dataset.number = "0" + (index + 1);
    const body = document.createElement("div");
    body.className = "step-body";
    const inner = document.createElement("div");
    inner.append(step.querySelector("p"));
    body.append(inner);
    step.append(body);
    button.addEventListener("click", () => {
      const top = scrollY + section.getBoundingClientRect().top;
      const travel = transfer.getBoundingClientRect().top - section.getBoundingClientRect().top;
      window.scrollTo({top:top + travel * index / (steps.length-1), behavior:"smooth"});
    });
    return {heading,button,body};
  });
  let frame = 0;
  function render() {
    frame = 0;
    if (reduced.matches) return;
    const box = section.getBoundingClientRect();
    const distance = transfer.getBoundingClientRect().top - box.top;
    const progress = Math.max(0,Math.min(1,-box.top / distance));
    const current = Math.round(progress * (steps.length-1));
    if (section.dataset.walk === String(current)) return;
    section.dataset.walk = current;
    steps.forEach(({button,body}, index) => {
      if (index === current) button.setAttribute("aria-current","step");
      else button.removeAttribute("aria-current");
      body.inert = index !== current;
    });
  }
  function schedule() {
    if (section.classList.contains("walking") === reduced.matches) configure();
    if (!reduced.matches && !frame) frame = requestAnimationFrame(render);
  }
  function configure() {
    section.classList.toggle("walking",!reduced.matches);
    delete section.dataset.walk;
    steps.forEach(({heading,button,body}) => {
      body.inert = false;
      heading.replaceChildren(reduced.matches ? button.textContent : button);
    });
    render();
  }
  reduced.addEventListener("change",configure);
  window.addEventListener("scroll",schedule,{passive:true});
  window.addEventListener("scrollend",schedule);
  window.addEventListener("resize",schedule);
  configure();
})();
