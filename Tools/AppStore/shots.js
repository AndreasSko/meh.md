const copy = {
  note: {h1: "Just *Markdown.*", sub: "A simple editor that feels native."},
  sync: {theme: "yellow", h1: "Pretty *nice sync.*",
    sub: "Your notes sync through iCloud within seconds.<br>Without yet another subscription."},
  merge: {h1: "The *cool part:*",
    sub: "Edit the same note on multiple devices, even offline. Your changes are merged automatically."},
  recents: {h1: "The best of *both worlds.*",
    sub: "I like organizing my notes in folders.<br>I also like getting to them quickly."},
  history: {h1: "Wait… I think the<br>*first version* was better.",
    sub: "You can always go back to an earlier state."},
  snippets: {theme: "dark", h1: "Tired of typing<br>the same things?", sub: "That's what *snippets* are for."},
  labs: {theme: "yellow", h1: "And then<br>there’s Labs.",
    sub: "A few experimental features<br>that are kind of cool."},
  widgets: {h1: "*Widgets.*", sub: "Open your most important notes right from the Home Screen."},
};
const themes = {};
const slide = new URLSearchParams(location.search).get("name");
const phone = (img, w, top) => ({img, frame: "phone", w, css: `left:50%;top:${top}px;transform:translateX(-50%)`});
const detail = (img, crop, scale, left, top, plain=false) =>
  ({img, crop, scale, plain, css: `left:${left}px;top:${top}px`});
const layouts = {iphone: {
  note: [phone("iphone-intro", 1090, 100)],
  sync: [
    {img: "mac-contact", frame:"mac", w: 1580, css:"left:75px;top:90px"},
    {img: "iphone-contact", frame:"phone", w:704, css:"left:150px;bottom:82px"},
  ],
  merge: [
    {img: "ipad-milk", frame: "ipad", w: 1100, css: "left:65px;top:125px"},
    {img: "iphone-oats", frame: "phone", w: 535, css: "right:68px;top:255px"},
    detail("iphone-milk", [41,740.4,380,133], 1.212, 168, 568),
    detail("iphone-oats", [41,740.4,380,133], 1.212, 750, 744),
    detail("iphone-merged", [0,409,730,607], 1.04, 105, 1295),
  ],
  recents: [phone("iphone-files", 950, 75)],
  history: [phone("iphone-versions", 970, 88),
    detail("iphone-versions", [10,2454,1264,324], 0.925, 75, 1862, true)],
  snippets: [phone("iphone-inserted", 1070, 114),
    detail("iphone-snippets", [477,1277,744,434], 1.04, 445, 1510, true)],
  widgets: [phone("iphone-widgets", 1250, 133)],
}};
document.head.insertAdjacentHTML("beforeend", `<style>
  .iphone {--h1:${({recents:105,snippets:116,history:106,sync:125})[slide] || 128}px}
  .iphone header {padding: 142px 64px 0}
  .iphone .sub {font-size:52px;color:#494946;letter-spacing:-.012em}
  .iphone.yellow .sub {color:#42350c}
  .iphone .callout.plain {box-shadow:0 0 0 2px #0001,0 26px 65px #0003}
  .iphone .phone, .iphone .ipad-frame {
    box-shadow:0 0 0 4px #393939,0 42px 85px #0002,0 12px 28px #0002;
  }
  ${slide === "snippets" ? "main .callout.plain {border-radius:106px;box-shadow:0 40px 84px #000b,0 0 0 3px #ffffff30}" : ""}
  ${slide === "merge" ? `
    .ipad-frame {--radius:34px!important}
    main .callout {box-shadow:0 0 0 6px var(--yellow),0 25px 65px #0002}
  ` : ""}
  .phone::before, .phone::after {
    content:"";position:absolute;left:50%;transform:translateX(-50%);background:#111;
  }
  .phone::before {
    top:calc(var(--bezel) - 1px);width:38%;height:2.9%;border-radius:0 0 12% 12% / 0 0 75% 75%;
  }
  .phone::after {
    bottom:calc(var(--bezel) * 1.6);width:34%;height:.54%;border-radius:99px;
  }
  .dark .phone::after {background:white}
  .iphone.dark header {padding-top:112px}
  .iphone.dark .phone {box-shadow:0 0 0 4px #48484a,0 22px 65px #0006}
  .iphone.dark .sub {opacity:1;color:#d4d4d9}
  .dark .sub mark {color:white}
  .dark .sub mark::after {bottom:-.12em;height:.14em}
  .sub:empty {display:none}
  .caption {text-align:center; font-size:54px; font-weight:650;letter-spacing:-.02em}
  .aside {font-size:46px;font-weight:500;line-height:1.28}
  .dark .aside {font-size:44px}
  .stripe {background:#ffda3aaa;mix-blend-mode:multiply;transform:rotate(-1deg);border-radius:8px}
</style>`);
function label(html, top, left=0, width=1320, cls="") {
  document.querySelector("main").insertAdjacentHTML("beforeend",
    `<div class="caption ${cls}" style="top:${top}px;left:${left}px;width:${width}px">${html}</div>`);
}
window.addEventListener("load", () => {
  if (device !== "iphone") return;
  if (slide === "recents") {
    label("With Recents, you can quickly access your latest notes<br>while everything stays organized in folders.", 2185, 0, 1320, "aside");
  }
  if (slide === "merge") {
    label("After syncing", 1160, 134, 490);
    const stage = document.querySelector("main");
    stage.insertAdjacentHTML("beforeend", `<svg width="1320" height="1200" fill="none">
      <path d="M398 765 V1105
               M980 938 Q980 995 855 995 H490 Q398 995 398 1105
               M370 1078 L398 1108 426 1078"
        stroke="#787872" stroke-width="7" stroke-linecap="round" stroke-linejoin="round"/></svg>`);
    for (const [x,y,w,h] of [[274,1718,111,26],[274,1816,206,26]]) {
      stage.insertAdjacentHTML("beforeend",
        `<div class="stripe" style="left:${x}px;top:${y}px;width:${w}px;height:${h}px"></div>`);
    }
    label("🤓 For the nerds out there: It's CRDTs under the hood<br>(pretty cool, I think..)", 2010, 0, 1320, "aside");
  }
  if (slide === "snippets") {
    label("Even today's date can<br>be added automatically.", 681, 626, 536, "aside");
    document.querySelector("main").insertAdjacentHTML("beforeend", `<svg width="1320" height="850" fill="none">
      <path d="M653 742 Q560 650 340 725 L320 740 M332 705 L316 742 357 751 M195 801 L323 798"
        stroke="#ffd83a" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/></svg>`);
  }
});
