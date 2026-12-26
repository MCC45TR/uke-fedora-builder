// SPDX-License-Identifier: MIT
// Included inside Panel. The signed atlas contains complete shaped phrases.
// Draw a separate metric in logical order so numbers and slot names stay LTR.
bool catalogText(string_view str, int x, int y, int size, Color ink, int space,
                 int align, bool bold) {
    if (shapedLabel(str, x, y, size, ink, space, align)) return true;
    auto pair = i18n::metricLabel(str);
    if (!pair.label || !face || size < 1) return false;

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
