// SPDX-License-Identifier: MIT
// Maintainer tool. See README.md. No Pango or gettext installation in Recovery.
#include <pango/pangocairo.h>
#include <zlib.h>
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
// Full shaped runs preserve joining, combining marks and bidi order. Save only
// coverage, two bits per pixel. The main font already covers Latin, Greek and Cyrillic.
static void masks(const map<string,string> &labels, ostream &header) {
    auto surface = cairo_image_surface_create(CAIRO_FORMAT_A8, 768, 96);
    auto cr = cairo_create(surface);
    auto layout = pango_cairo_create_layout(cr);
    auto font = pango_font_description_from_string("Noto Sans 16px");
    pango_layout_set_font_description(layout, font);
    pango_font_description_free(font);
    ofstream output("po/labels.bin", ios::binary);
    output.exceptions(ios::badbit | ios::failbit);
    header << "inline constexpr Mask masks[]={\n";
    for (auto &[s,code] : labels) {
        // Keep leading acronyms such as USB from choosing an LTR paragraph.
        auto direction = i18n::rtl(code) ? PANGO_DIRECTION_RTL : PANGO_DIRECTION_LTR;
        pango_layout_set_auto_dir(layout, false);
        pango_context_set_base_dir(pango_layout_get_context(layout), direction);
        pango_context_set_language(pango_layout_get_context(layout), pango_language_from_string(code.c_str()));
        pango_layout_context_changed(layout);
        pango_layout_set_text(layout, s.data(), s.size());
        PangoRectangle r;
        pango_layout_get_pixel_extents(layout,&r,nullptr);
        if (pango_layout_get_unknown_glyphs_count(layout) || r.width > 760 || r.height > 92 || r.width < 1 || r.height < 1)
            throw runtime_error(code+" "+s);
        cairo_set_operator(cr, CAIRO_OPERATOR_CLEAR);
        cairo_paint(cr);
        cairo_set_operator(cr, CAIRO_OPERATOR_OVER);
        cairo_move_to(cr, -r.x, -r.y);
        pango_cairo_show_layout(cr,layout);
        cairo_surface_flush(surface);
        auto pixels = cairo_image_surface_get_data(surface);
        vector<unsigned char> raw((r.width*r.height+3)/4);
        for (int y=0,i=0;y<r.height;y++)
            for (int x=0;x<r.width;x++,i++)
                raw[i/4] |= ((pixels[y*768+x]+42)/85) << (2*(i%4));
        auto size = compressBound(raw.size());
        vector<unsigned char> data(size);
        if (compress2(data.data(),&size,raw.data(),raw.size(),9)!=Z_OK) throw runtime_error(s);
        header << "{\"" << s << "\"," << r.width << ',' << r.height << ',' << output.tellp() << ',' << size
               << (i18n::rtl(code) ? ",true" : "") << "},\n";
        output.write(reinterpret_cast<char*>(data.data()),size);
    }
    output.close();
    header << "};\ninline constexpr unsigned char bitmap[]={\n#embed \"po/labels.bin\"\n};\n";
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
    string table = "inline constexpr Locale locales[]={\n";
    for (int i=1;i<argc;i++) {
        string code = filesystem::path(argv[i]).stem();
        auto messages = parse(argv[i]);
        compile(code,messages);
        auto name = "mo"+to_string(i);
        header << "inline constexpr unsigned char " << name << "[]={\n#embed \"po/" << code << ".mo\"\n};\n";
        table += "{\"" + code + "\"," + name + "},\n";
        for (auto &[id,s] : messages)
            for (auto p=s.c_str();*p;p=g_utf8_next_char(p)) {
                auto c = g_utf8_get_char(p);
                if ((c>=0x530 && c<0x1e00) || c>=0x3000)
                    labels.emplace(s,code);
            }
    }
    header << table << "};\n";
    masks(labels,header);
    header << "#ifdef __clang__\n#pragma clang diagnostic pop\n#endif\n";
    header.close();
}
