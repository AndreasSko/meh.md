// Wide drafts keep the phone copy and use platform-specific window captures.
(() => {
  const platform = new URLSearchParams(location.search).get("device");
  if (platform === "iphone") return;
  const mac = platform === "mac";
  const width = mac ? 2880 : 2048;
  const frame = (img, type, w, left, top) =>
    ({img, frame:type, w, css:`left:${left}px;top:${top}px`});
  const native = (suffix, w, top, left=(width-w)/2) =>
    frame((mac ? "mac-" : "ipad-") + suffix, mac ? "mac" : "ipad", w, left, top);
  if (mac) {
    copy[slide].h1 = copy[slide].h1.replace("<br>", " ");
    copy[slide].sub = copy[slide].sub.replace("<br>", " ");
  }
  document.head.insertAdjacentHTML("beforeend", `<style>
    .mac header {padding:85px 95px 0}
    .ipad header {padding:128px 88px 0}
    .mac {--h1:124px;--sub:56px}
    .ipad {--h1:142px;--sub:63px}
    .sub {color:#454542;margin-top:38px}
    .dark .sub {color:#dadadd}
    ${slide === "history" ? `
      .callout.plain img {mask-image:linear-gradient(to bottom,transparent 0%,black 2%)}
      .callout.plain::after {
        content:"";position:absolute;inset:0 40% 75% 0;
        background:linear-gradient(var(--paper) 80%,transparent);
      }` : ""}
    ${slide === "recents" ? `
      .mac .callout.plain {border:10px solid var(--paper);box-sizing:content-box;border-radius:46px}
    ` : ""}
    .ipad.dark .callout.plain {border-radius:88px}
    .dark .aside {background:#292929;padding:24px;border-radius:36px;box-shadow:0 12px 50px #0005}
    .aside {font-size:50px}
    .callout.plain {box-shadow:0 0 0 2px #0001,0 30px 70px #0003}
  </style>`);
  layouts[mac ? "mac" : "ipad"] = {
    note: [native("intro", mac ? 2010 : 1780, 100)],
    sync: mac ? [native("contact-narrow", 1740, 95, 350),frame("iphone-contact","phone",604,1930,145)]
      : [native("contact",1570,105,106),frame("iphone-contact","phone",704,1230,648)],
    recents: [native("files",mac ? 1610 : 1310,65,mac ? 770 : 475),
      mac ? detail("mac-files",[2,94,554,900],1.10,590,137,true)
        : detail("ipad-files",[21,290,516,1080],1.29,256,261,true)],
    widgets: [native("widgets",1930,300)],
    history: [native("versions",mac ? 1760 : 1380,68),
      mac ? detail("mac-versions",[900,1380,720,221],1.95,923,918,true)
        : detail("ipad-versions",[635,2135,696,225],1.64,585,1645,true)],
    snippets: mac ? [
      native("inserted",1850,86,300),
      detail("mac-snippets",[1600,96,310,285],2.01,1920,152,true),
    ] : [
      native("inserted",1530,86),
      detail("ipad-snippets",[1177,1411,446,258],1.66,1175,1490,true),
    ],
    merge: mac ? [
      native("shopping",1480,100,150),frame("iphone-oats","phone",510,1390,112),
      detail("iphone-milk",[41,740.4,380,133],1.15,647,470),
      detail("iphone-oats",[41,740.4,380,133],1.15,1427,554),
      detail("iphone-merged",[0,409,730,607],1,2050,323),
    ] : [
      frame("ipad-milk","ipad",1450,98,95),frame("iphone-oats","phone",710,1220,220),
      detail("iphone-milk",[41,740.4,380,133],1.55,341,648),
      detail("iphone-oats",[41,740.4,380,133],1.55,1280,843),
      detail("iphone-merged",[0,409,730,607],1.25,168,1308),
    ],
  };
  window.addEventListener("load", () => {
    if (mac && slide === "snippets") {
      label("Even today's date can<br>be added automatically.",794,1900,740,"aside");
      document.querySelector("main").insertAdjacentHTML("beforeend",`<svg width="2880" height="1150" fill="none">
        <path d="M1870 905 Q1450 835 913 844 M937 825 L911 844 941 862 M825 897 L912 895"
          stroke="#ffd83a" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/></svg>`);
    }
    if (!mac && slide === "snippets") {
      label("Even today's date can<br>be added automatically.",968,1300,620,"aside");
      document.querySelector("main").insertAdjacentHTML("beforeend",`<svg width="2048" height="1150" fill="none">
        <path d="M1320 1018 Q1170 952 942 1025 M963 997 L940 1026 978 1035 M850 1077 L942 1075"
          stroke="#ffd83a" stroke-width="7" stroke-linecap="round" stroke-linejoin="round"/></svg>`);
    }
    if (slide === "recents") label("With Recents, you can quickly access your latest notes<br>while everything stays organized in folders.",mac ? 1300 : 1980,0,width,"aside");
    if (slide === "merge") {
      const result = document.querySelector("main .callout:last-child");
      for (const [y,w] of [[406,108],[501,198]]) {
        const scale = mac ? 1 : 1.25;
        result.insertAdjacentHTML("beforeend", `<div class="stripe" style="position:absolute;left:${162*scale}px;top:${y*scale}px;width:${w*scale}px;height:${24*scale}px"></div>`);
      }
      label("After syncing",mac ? 206 : 1208,mac ? 2050 : 168,mac ? 730 : 912);
      const path = mac ? "M865 655 V763 Q865 805 915 805 H1975 M1645 734 V805 M1945 775 L1975 805 1945 835"
        : "M636 900 V1130 M1574 1090 Q1574 1150 1514 1150 H1140 Q1090 1150 1090 1100 V1060 Q1090 1000 1030 1000 H636 M604 1098 L636 1130 668 1098";
      document.querySelector("main").insertAdjacentHTML("beforeend",`<svg width="${width}" height="1200" fill="none"><path d="${path}" stroke="#787872" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/></svg>`);
      label("🤓 For the nerds out there: It's CRDTs under the hood (pretty cool, I think..)",mac ? 1300 : 2100,0,width,"aside");
    }
  });
})();
