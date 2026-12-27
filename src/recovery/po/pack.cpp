// SPDX-License-Identifier: MIT
// Maintainer tool. See README.md. No Pango or gettext installation in Recovery.
#include <pango/pangocairo.h>
#include <fstream>
#include <iostream>
#include <map>
#include <string>
#include <stdexcept>
#include <filesystem>
#include <vector>
#include "../i18n_direction.hpp"
using namespace std;
using Messages = map<string, string>;

static string quotedField(string line, string prefix) {
    if (!line.starts_with(prefix + " \"") || !line.ends_with('"')) throw runtime_error(line);
    string value = line.substr(prefix.size() + 2, line.size() - prefix.size() - 3);
    for (size_t at = 0; (at = value.find("\\n", at)) != string::npos; )
        value.replace(at, 2, "\n");
    if (value.find_first_of("\"\\") != string::npos || !g_utf8_validate(value.c_str(), value.size(), nullptr))
        throw runtime_error(line);
    return value;
}
static Messages parse(string file) {
    ifstream input(file);
    Messages messages;
    for (string line; getline(input, line); ) {
        if (line.empty() || line[0] == '#') continue;
        auto id = quotedField(line, "msgid");
        getline(input, line);
        auto value = quotedField(line, "msgstr");
        if (value.empty() || !messages.emplace(id, value).second)
            throw runtime_error(file + " " + id);
    }
    if (!messages.contains("") || !messages.contains("Language name"))
        throw runtime_error(file);
    return messages;
}
// GNU MO revision 0, little endian, sorted tables without a hash table.
static void compile(string code, const Messages &messages) {
    ofstream out("po/" + code + ".mo", ios::binary);
    out.exceptions(ios::badbit | ios::failbit);
    unsigned count = messages.size();
    auto word = [&](unsigned v) {
        for (int i = 0; i < 4; ++i) out.put((v >> (i*8)) & 255);
    };
    for (auto v : {0x950412deu,0u,count,28u,28u+8*count,0u,0u}) word(v);
    unsigned offset = 28+16*count;
    for (bool data : {false, true})
        for (bool translated : {false, true})
            for (auto &[id, value] : messages) {
                auto &s = translated ? value : id;
                if (data) out << s << '\0';
                else { word(s.size()); word(offset); offset += s.size() + 1; }
            }
    out.close();
}
// Shape on the build host. Each run stores glyph indices and relative pixel
// positions in visual order. Reuse the same coverage for every occurrence,
// including isolated words used by wrapped paragraphs.
static void masks(const map<string,string> &labels, ostream &header) {
    auto surface = cairo_image_surface_create(CAIRO_FORMAT_A8, 128, 128);
    auto cr = cairo_create(surface);
    auto layout = pango_cairo_create_layout(cr);
    auto font = pango_font_description_from_string("Noto Sans 16px");
    pango_layout_set_font_description(layout, font);
    pango_font_description_free(font);
    ofstream output("po/labels.bin", ios::binary);
    output.exceptions(ios::badbit | ios::failbit);
    map<pair<PangoFont *, PangoGlyph>, unsigned> indices;
    vector<unsigned char> atlas;
    string table = "inline constexpr Glyph glyphs[]={\n";
    header << "inline constexpr Mask masks[]={\n";
    auto single = pango_glyph_string_new();
    pango_glyph_string_set_size(single,1);
    for (auto &[s,code] : labels) {
        auto direction = i18n::rtl(code) ? PANGO_DIRECTION_RTL : PANGO_DIRECTION_LTR;
        pango_layout_set_auto_dir(layout, false);
        auto context = pango_layout_get_context(layout);
        pango_context_set_base_dir(context, direction);
        pango_context_set_language(context, pango_language_from_string(code.c_str()));
        pango_layout_context_changed(layout);
        pango_layout_set_text(layout, s.data(), s.size());
        if (pango_layout_get_unknown_glyphs_count(layout)) throw runtime_error(code+" "+s);
        struct Position { int x,y; unsigned index; };
        vector<Position> positions;
        int left=INT_MAX,top=INT_MAX,right=INT_MIN,bottom=INT_MIN;
        auto it = pango_layout_get_iter(layout);
        do {
            auto run = pango_layout_iter_get_run_readonly(it);
            if (!run) continue;
            auto face = run->item->analysis.font;
            PangoRectangle bounds;
            pango_layout_iter_get_run_extents(it,nullptr,&bounds);
            int pen = bounds.x, baseline = pango_layout_iter_get_baseline(it);
            for (int i=0; i<run->glyphs->num_glyphs; ++i) {
                auto g = run->glyphs->glyphs[i];
                int x = PANGO_PIXELS(pen + g.geometry.x_offset);
                int y = PANGO_PIXELS(baseline + g.geometry.y_offset);
                pen += g.geometry.width;
                PangoRectangle r;
                pango_font_get_glyph_extents(face,g.glyph,&r,nullptr);
                pango_extents_to_pixels(&r,nullptr);
                if (!r.width || !r.height) continue;
                if (r.width>128 || r.height>128) throw runtime_error(s);
                x += r.x;
                y += r.y;
                left=min(left,x); top=min(top,y);
                right=max(right,x+r.width); bottom=max(bottom,y+r.height);
                auto [index,fresh] = indices.emplace(make_pair(face,g.glyph),indices.size());
                if (fresh) {
                    if (indices.size()>65536) throw runtime_error("glyph index overflow");
                    g_object_ref(face); // keep cache keys valid across language changes
                    cairo_set_operator(cr,CAIRO_OPERATOR_CLEAR);
                    cairo_paint(cr);
                    cairo_set_operator(cr,CAIRO_OPERATOR_OVER);
                    cairo_move_to(cr,-r.x,-r.y);
                    g.geometry = {};
                    single->glyphs[0] = g;
                    pango_cairo_show_glyph_string(cr,face,single);
                    cairo_surface_flush(surface);
                    auto pixels = cairo_image_surface_get_data(surface);
                    auto base = atlas.size();
                    table += "{" + to_string(base) + "," + to_string(r.width) + "," + to_string(r.height) + "},\n";
                    atlas.resize(base+(r.width*r.height+3)/4);
                    for (int row=0,n=0;row<r.height;++row)
                        for (int col=0;col<r.width;++col,++n)
                            atlas[base+n/4] |= ((pixels[row*128+col]+42)/85) << (2*(n%4));
                }
                positions.push_back({x,y,index->second});
            }
        } while (pango_layout_iter_next_run(it));
        pango_layout_iter_free(it);
        if (positions.empty() || right-left>8192 || bottom-top>128) throw runtime_error(code+" "+s);
        header << "{\"" << s << "\"," << right-left << ',' << bottom-top << ',' << output.tellp()
               << ',' << positions.size()*4 << (i18n::rtl(code) ? ",true" : "") << "},\n";
        int previous = left;
        for (auto [x,y,index] : positions) {
            int delta = x-previous;
            if (delta < -128 || delta>127) throw runtime_error(code+" "+s);
            output.put(index & 255).put(index >> 8).put(delta & 255).put(y-top);
            previous=x;
        }
    }
    for (auto &[key,index] : indices) g_object_unref(key.first);
    header << "};\n" << table << "};\ninline constexpr unsigned atlasOffset=" << output.tellp()
           << ";\ninline constexpr unsigned char bitmap[]={\n#embed \"po/labels.bin\"\n};\n";
    output.write(reinterpret_cast<const char*>(atlas.data()),atlas.size());
    output.close();
    pango_glyph_string_free(single);
    g_object_unref(layout);
    cairo_destroy(cr);
    cairo_surface_destroy(surface);
}
int main(int argc,char **argv) {
    ofstream header("i18n_data.hpp");
    header.exceptions(ios::badbit | ios::failbit);
    header << "// Generated from po/*.po by po/pack.cpp. See po/README.md.\n"
              "#ifdef __clang__\n#pragma clang diagnostic push\n#pragma clang diagnostic ignored \"-Wc23-extensions\"\n#endif\n";
    map<string,string> labels;
    auto source = parse("po/en.po");
    string table = "inline constexpr Locale locales[]={\n";
    for (int i=1;i<argc;i++) {
        string code = filesystem::path(argv[i]).stem();
        auto messages = parse(argv[i]);
        for (auto &[id,value] : source)
            if (!messages.contains(id) || messages.at(id).find_first_not_of(' ')==string::npos)
                throw runtime_error("Missing translation in " + code + ": " + id);
        if (messages.size()!=source.size()) throw runtime_error("Extra messages in "+code);
        compile(code,messages);
        auto name = "mo"+to_string(i);
        header << "inline constexpr unsigned char " << name << "[]={\n#embed \"po/" << code << ".mo\"\n};\n";
        table += "{\"" + code + "\"," + name + "},\n";
        // Store full phrases and the segments needed at line breaks.
        for (auto &[id,s] : messages) {
            bool shape = false;
            auto begin = s.c_str();
            auto word = [&](const char *end) {
                if (shape && end>begin) labels.emplace(string(begin,end),code);
                shape=false;
            };
            for (auto p=s.c_str();*p;p=g_utf8_next_char(p)) {
                auto c = g_utf8_get_char(p);
                if (i18n::shaped(c)) labels.emplace(s,code);
                if (c==' ' || i18n::ideograph(c)) {
                    word(p);
                    begin=g_utf8_next_char(p);
                    if (c!=' ') labels.emplace(string(p,begin),code);
                } else shape |= i18n::shaped(c);
            }
            word(s.c_str()+s.size());
        }
    }
    header << table << "};\n";
    masks(labels,header);
    header << "#ifdef __clang__\n#pragma clang diagnostic pop\n#endif\n";
    header.close();
}
