// SPDX-License-Identifier: MIT
// Included inside Panel. The signed atlas contains complete shaped phrases.
// Draw a separate metric in logical order so numbers and slot names stay LTR.
// Wrapped strings and combined labels have no single entry in the atlas.
// Lay out their shaped words and plain numeric/technical fields together.
bool catalogPieces(string_view s, int x, int y, int size, Color ink, int space, int align, bool bold) {
    if (!face || size<1 || s.size()>8192 ||
        none_of(s.begin(),s.end(),[](unsigned char c) { return c>=0xd4; })) return false;
    struct Piece { string_view word; int width; };
    vector<Piece> parts;
    int total = 0;
    const i18n::Mask *first = nullptr;
    FT_Set_Pixel_Sizes(face,0,size);
    while (!s.empty()) {
        auto start = s;
        unsigned c = next(s);
        if (c!=' ' && !i18n::ideograph(c))
            while (!s.empty() && s.front()!=' ') {
                auto rest = s;
                if (i18n::ideograph(next(rest))) break;
                s=rest;
            }
        auto word = start.substr(0,start.size()-s.size());
        int w = 0;
        if (auto m = i18n::mask(word)) {
            if (!first) first=m;
            w = int(m->width)*size/max(16,int(m->height));
        } else {
            for (auto v=word; !v.empty(); )
                if (!FT_Load_Char(face,next(v),FT_LOAD_DEFAULT))
                    w += face->glyph->advance.x >> 6;
        }
        parts.push_back({word,max(1,w)});
        total+=parts.back().width;
    }
    if (!first || parts.size()<2) return false;
    int width = min(space,total);
    x += (space-width)*align/2;
    int pos=0;
    for (auto &part : parts) {
        int a = int(int64_t(pos)*width/total);
        pos += part.width;
        int b = int(int64_t(pos)*width/total);
        if (part.word!=" " && b>a)
            text(part.word,x+(first->rightToLeft ? width-b : a),y,size,ink,b-a,0,bold);
    }
    return true;
}
bool catalogText(string_view str, int x, int y, int size, Color ink, int space,
                 int align, bool bold) {
    if (shapedLabel(str, x, y, size, ink, space, align)) return true;
    auto pair = i18n::metricLabel(str);
    if (!pair.label) return catalogPieces(str,x,y,size,ink,space,align,bold);
    if (!face || size < 1) return false;

    int metricWidth = 0;
    FT_Set_Pixel_Sizes(face, 0, size);
    for (unsigned char c : pair.metric) {
        if (FT_Load_Char(face, c, FT_LOAD_DEFAULT)) return false;
        metricWidth += face->glyph->advance.x >> 6;
    }
    const int gap = max(1, size / 4);
    const int labelWidth = max(1, int(pair.label->width) * size /
                                     max(16, int(pair.label->height)));
    const int natural = metricWidth + gap + labelWidth;
    const int width = min(natural, space);
    const int metric = int(int64_t(metricWidth) * width / natural);
    const int label = width - metric - max(1, gap * width / natural);
    if (metric < 1 || label < 1) return false;
    x += (space - width) * align / 2;
    int labelX = pair.metricFirst ? x + width - label : x;
    int metricX = pair.metricFirst ? x : x + width - metric;
    if (!shapedLabel(pair.label->text, labelX, y, size, ink, label, 0)) return false;
    text(pair.metric, metricX, y, size, ink, metric, 1, bold);
    return true;
}
