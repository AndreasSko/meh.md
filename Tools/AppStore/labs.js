// The same two examples stack in portrait and sit side by side on Mac.
if (slide === "labs") {
  const platform = new URLSearchParams(location.search).get("device");
  const mac = platform === "mac", ipad = platform === "ipad";
  if (ipad) {
    copy.labs.h1 = copy.labs.h1.replace("<br>", " ");
    copy.labs.sub = copy.labs.sub.replace("<br>", " ");
  }
  // Crops are in raw capture pixels. Keep the dismiss button out of
  // the speaker excerpt, leaving the actual running timer visible.
  const {talk, close, lines, scale} = {
    iphone: {talk: [0,310,1284,642], close: [879,87,41],
      lines: [0,483,178], scale: 1.14},
    ipad: {talk: [570,175,1000,413], close: [712,99,27],
      lines: [585,293,117], scale: 1.71},
    mac: {talk: [720,112,928,484], close: [681,99,21],
      lines: [727,227,117], scale: 1.71},
  }[platform];
  const talkWidth = ipad ? 1450 : mac ? 1250 : 1142;
  const zoom = talkWidth / talk[2];
  const left = mac ? 1520 : ipad ? 420 : 90;
  const top = mac ? 398 : ipad ? 1396 : 1350;
  const [x,y,step] = lines;
  const line = (index, width, offset) => detail(platform + "-rules",
    [x,y + step*index,width/scale,144/scale],scale,left+offset,top+275*index,true);
  layouts[platform].labs = [
    detail(platform + "-speaker",talk,zoom,mac ? 110 : ipad ? 299 : 89,mac ? 398 : 395,true),
    line(0,1094,0), line(1,790,210), line(2,1070,10),
  ];
  document.head.insertAdjacentHTML("beforeend", `<style>
    .ipad header {padding-top:96px}
    .iphone header {padding-top:94px}
    .iphone h1 {font-size:129px;line-height:1}
    .iphone .sub {margin-top:24px;font-size:55px}
    .caption.labs {text-align:left;font-size:${ipad ? 56 : 52}px;font-weight:500;line-height:1.22;letter-spacing:-.012em}
    .labs strong {display:block;font-size:${ipad ? 84 : 76}px;letter-spacing:-.03em;margin-bottom:14px}
    main .callout:first-child {transform:rotate(-1.6deg)}
    main .callout:first-child::before {
      content:"";position:absolute;inset:0;z-index:1;
      background:radial-gradient(circle at ${close[0]*zoom}px ${close[1]*zoom}px,
        #f7f6f3 ${close[2]*zoom}px,transparent ${(close[2]+10)*zoom}px)
    }
    main .callout:first-child::after {
      content:"";position:absolute;inset:0;background:linear-gradient(transparent 50%,var(--paper) 98%)
    }
    main .callout:nth-child(2) {transform:rotate(1.3deg)}
    main .callout:nth-child(3) {transform:rotate(-1.3deg)}
    main .callout:nth-child(4) {transform:rotate(1deg)}
    .notes text {font:bold 55px "Bradley Hand";fill:#27231a}
    .notes path {stroke:#27231a;stroke-width:6;fill:none;stroke-linecap:round;stroke-linejoin:round}
    footer {position:absolute;bottom:${mac ? 95 : 67}px;width:100%;text-align:center;
      letter-spacing:-.02em;font-size:${ipad ? 56 : 52}px;font-weight:600}
    footer span {font-weight:450}
  </style>`);
  window.addEventListener("load", () => {
    const width = mac ? 1250 : ipad ? 1450 : 1140;
    const inset = ipad ? 299 : mac ? 110 : 90;
    label("<strong>Speaker Mode</strong>I occasionally give talks and wanted to keep an eye on the time without leaving my notes.",
      100, inset, width, "labs");
    label("<strong>Text Rules</strong>Write your own JavaScript to change how your notes look. Your Markdown stays untouched.",
      mac ? 100 : ipad ? 1094 : 1080, mac ? left : inset, width, "labs");
    document.querySelector("main").insertAdjacentHTML("beforeend", `
      <svg width="1320" height="800" class="notes" style="left:${left-90}px;top:${top}px">
        <text x="372" y="221" transform="rotate(-2 372 221)">Adds up my reps</text>
        <path d="M845 206 Q927 225 976 174 M946 179 L978 170 973 201"/>
        <text x="478" y="493" transform="rotate(1 478 493)">Links to my issue tracker</text>
        <path d="M448 478 Q361 465 455 435 M430 423 L461 433 442 455"/>
        <text x="307" y="772" transform="rotate(-2 307 772)">Counts down the days</text>
        <path d="M862 754 Q939 762 969 716 M937 720 L971 712 967 740"/>
      </svg>`);
    document.body.insertAdjacentHTML("beforeend",
      "<footer>Or anything else you <span>(or your AI)</span> can think of.</footer>");
  });
}
