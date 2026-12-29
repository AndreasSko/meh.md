// Replace example.com with your host below, in linksTo and url.
// Guide: https://github.com/AndreasSko/meh.md/blob/main/docs/text-rules.md
rule({
  api: 1,
  name: "Issue Links",
  description: "Turn #42 into a link. Edit the script to use your project URL.",
  example: "Issue #42 is fixed, see #43.",
  linksTo: ["https://example.com/"],
  block(block) {
    const decorations = [];
    for (const match of block.text.matchAll(/#(\d+)/g)) {
      decorations.push({
        kind: "link",
        start: match.index,
        end: match.index + match[0].length,
        url: "https://example.com/issues/" + match[1],
      });
    }
    return { decorations };
  },
});
