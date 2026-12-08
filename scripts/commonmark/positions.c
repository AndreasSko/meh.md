#include <stdio.h>
#include <stdlib.h>
#include "cmark.h"
#include "node.h"

/* Emit block types before the standard XML, in the same traversal order. */
int main(void) {
    char buffer[4096];
    size_t count;
    cmark_parser *parser = cmark_parser_new(CMARK_OPT_SOURCEPOS | CMARK_OPT_UNSAFE);
    while ((count = fread(buffer, 1, sizeof buffer, stdin)) != 0) {
        cmark_parser_feed(parser, buffer, count);
    }
    if (ferror(stdin)) {
        cmark_parser_free(parser);
        return 1;
    }
    cmark_node *doc = cmark_parser_finish(parser);
    cmark_iter *iter = cmark_iter_new(doc);
    cmark_event_type event;
    while ((event = cmark_iter_next(iter)) != CMARK_EVENT_DONE) {
        cmark_node *node = cmark_iter_get_node(iter);
        if (event == CMARK_EVENT_ENTER && cmark_node_get_type(node) == CMARK_NODE_CODE_BLOCK) {
            putchar(node->as.code.fenced ? 'F' : 'I');
        }
    }
    putchar('\n');
    char *xml = cmark_render_xml(doc, CMARK_OPT_SOURCEPOS);
    fputs(xml, stdout);
    free(xml);
    cmark_iter_free(iter);
    cmark_node_free(doc);
    cmark_parser_free(parser);
    return 0;
}
