// SPDX-License-Identifier: MIT
#pragma once
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <ft2build.h>
#include <iterator>
#include <linux/input.h>
#include <poll.h>
#include <string>
#include <string_view>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <vector>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include FT_FREETYPE_H

using namespace std;
using namespace std::chrono;
using Clock = steady_clock;
using Color = uint32_t;
#include <zlib.h>
#include "grafit_art.hpp"
#include "i18n.hpp"
#include FT_SYNTHESIS_H

struct Rect {
    int x, y, w, h;
    Rect cell(int col, int row, int nx, int ny, int gap = 0) const {
        int dx = col * (w + gap) / nx, dy = row * (h + gap) / ny;
        return {x + dx, y + dy, (col + 1) * (w + gap) / nx - dx - gap,
                (row + 1) * (h + gap) / ny - dy - gap};
    }
    Rect pad(int dx, int dy) const { return {x + dx, y + dy, w - 2 * dx, h - 2 * dy}; }
};
inline Color mix(Color a, Color b, int alpha) {
    Color c = 0;
    for (int shift : {0, 8, 16})
        c |= ((((a >> shift) & 255) * (255 - alpha) + ((b >> shift) & 255) * alpha) / 255) << shift;
    return c;
}

struct Panel {
    int fd = -1, w = 0, h = 0, rot = 0, logicalW = 0, logicalH = 0;
    uint32_t stride = 0, fb = 0, crtc = 0, connector = 0;
    drmModeModeInfo mode{};
    static constexpr array<int,4> rates{60,90,120,144};
    array<drmModeModeInfo,4> panelModes{};
    void rememberMode(const drmModeModeInfo &m) {
        if (m.hdisplay!=mode.hdisplay || m.vdisplay!=mode.vdisplay ||
            (m.flags & (DRM_MODE_FLAG_INTERLACE | DRM_MODE_FLAG_DBLSCAN))) return;
        for (size_t i=0;i<rates.size();++i)
            if (int(m.vrefresh)==rates[i] && !panelModes[i].vrefresh) panelModes[i]=m;
    }
    bool setRate(int hz) {
        auto found = find(rates.begin(),rates.end(),hz);
        if(found==rates.end() || !connector || !crtc || !fb || fd<0) return false;
        auto target=panelModes[found-rates.begin()];
        if(!target.vrefresh || target.hdisplay!=w || target.vdisplay!=h) return false;
        if(mode.vrefresh==target.vrefresh) return true;
        if(drmModeSetCrtc(fd,crtc,fb,0,0,&connector,1,&target)) return false;
        auto actual=drmModeGetCrtc(fd,crtc);
        bool ok=actual && actual->mode_valid && actual->buffer_id==fb &&
                actual->mode.vrefresh==target.vrefresh && actual->mode.hdisplay==w &&
                actual->mode.vdisplay==h;
        if(actual) drmModeFreeCrtc(actual);
        if(ok) mode=target;
        else drmModeSetCrtc(fd,crtc,fb,0,0,&connector,1,&mode);
        return ok;
    }
    Color *scan = nullptr;
    FT_Library lib{};
    FT_Face face{};
    vector<Color> pixels;
    size_t mapped = 0;
    Panel() = default;
    Panel(const Panel &) = delete;
    Panel &operator=(const Panel &) = delete;
    void releaseDisplay() {
        if (scan && mapped)
            munmap(scan, mapped);
        if (fd >= 0)
            close(fd);
        fd = -1;
        scan = nullptr;
        mapped = 0;
        fb = connector = crtc = 0;
    }
    ~Panel() {
        releaseDisplay();
        if (face)
            FT_Done_Face(face);
        if (lib)
            FT_Done_FreeType(lib);
    }
    // Why the last openCard() attempt stopped, per card. Read by the log.
    string stage;
    bool fail(const char *what, bool with_errno = true) {
        stage = what;
        if (with_errno)
            stage += " errno=" + to_string(errno);
        return false;
    }
    bool openCard(int index) {
        string dev = "/dev/dri/card" + to_string(index);
        stage.clear();
        fd = open(dev.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0)
            return errno == ENOENT ? fail("absent", false) : fail("open");
        auto res = drmModeGetResources(fd);
        if (!res)
            return fail("no KMS resources");
        int dsi = 0;
        string seen;
        for (int i = 0; i < res->count_connectors && !connector; i++) {
            auto c = drmModeGetConnector(fd, res->connectors[i]);
            if (!c)
                continue;
            if (c->connector_type == DRM_MODE_CONNECTOR_DSI) {
                dsi++;
                seen += " DSI-" + to_string(c->connector_type_id) + " connection=" +
                        to_string(c->connection) + " modes=" + to_string(c->count_modes) +
                        " encoders=" + to_string(c->count_encoders);
            }
            if (c->connector_type == DRM_MODE_CONNECTOR_DSI &&
                c->connection == DRM_MODE_CONNECTED && c->count_modes) {
                for (int j = 0; j < c->count_encoders && !crtc; j++) {
                    auto e = drmModeGetEncoder(fd, c->encoders[j]);
                    if (!e)
                        continue;
                    crtc = e->crtc_id;
                    for (int k = 0; k < res->count_crtcs && !crtc; k++)
                        if (e->possible_crtcs & (1u << k))
                            crtc = res->crtcs[k];
                    drmModeFreeEncoder(e);
                }
                if (crtc) {
                    connector = c->connector_id;
                    mode = c->modes[0];
                    panelModes={};
                    for (int j = 0; j < c->count_modes; j++) {
                        auto &m = c->modes[j];
                        rememberMode(m);
                        if (m.hdisplay == mode.hdisplay && m.vdisplay == mode.vdisplay &&
                            m.vrefresh == 60)
                            mode = m;
                    }
                }
            }
            drmModeFreeConnector(c);
        }
        int connectors = res->count_connectors, crtcs = res->count_crtcs;
        drmModeFreeResources(res);
        if (!connector)
            return fail((dsi ? "no usable DSI:" + seen
                             : "no DSI connector, connectors=" + to_string(connectors) +
                                   " crtcs=" + to_string(crtcs))
                            .c_str(),
                        false);
        w = mode.hdisplay;
        h = mode.vdisplay;
        drm_mode_create_dumb create{};
        create.width = w;
        create.height = h;
        create.bpp = 32;
        if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &create))
            return fail("create dumb buffer");
        stride = create.pitch / 4;
        if (drmModeAddFB(fd, w, h, 24, 32, create.pitch, create.handle, &fb))
            return fail("add framebuffer");
        drm_mode_map_dumb map{};
        map.handle = create.handle;
        if (drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &map))
            return fail("map dumb buffer");
        auto ptr = mmap(nullptr, create.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, map.offset);
        if (ptr == MAP_FAILED)
            return fail("mmap");
        scan = static_cast<Color *>(ptr);
        mapped = create.size;
        if (drmModeSetCrtc(fd, crtc, fb, 0, 0, &connector, 1, &mode) != 0)
            return fail("set CRTC");
        stage = "ok " + to_string(w) + "x" + to_string(h) + "@" + to_string(mode.vrefresh);
        return true;
    }
    int card = -1;
    // One line per change of the card state, not one per attempt.
    string last;
    void note(int attempt, const string &round) {
        if (round == last || trace_lines >= 24)
            return;
        last = round;
        trace_lines++;
        panel_trace_text() += "attempt " + to_string(attempt + 1) + " (+" +
                              to_string(attempt * 250) + " ms): " + round + "\n";
    }
    int trace_lines = 0;
    static string &panel_trace_text() {
        static string text;
        return text;
    }
    bool init(const char *font, bool preview) {
        if (FT_Init_FreeType(&lib) || FT_New_Face(lib, font, 0, &face))
            return false;
        if (preview) {
            w = 1280;
            h = 854;
        } else
            for (int tries = 0; !scan && tries < 60; tries++) {
                string round;
                for (int i = 0; i < 8; i++) {
                    bool ok = openCard(i);
                    if (stage != "absent")
                        round += "card" + to_string(i) + ": " + stage + "; ";
                    if (ok) {
                        card = i;
                        break;
                    }
                    releaseDisplay();
                }
                note(tries, round.empty() ? string("no DRM card") : round);
                if (!scan)
                    usleep(250000);
            }
        if (!preview && !scan)
            return false;
        pixels.resize(w * h);
        rotate(0);
        return true;
    }
    void rotate(int r) {
        rot = r % 4;
        logicalW = rot % 2 ? h : w;
        logicalH = rot % 2 ? w : h;
    }
    pair<int, int> logical(int x, int y) const {
        switch (rot) {
        case 1:
            return {y, w - 1 - x};
        case 2:
            return {w - 1 - x, h - 1 - y};
        case 3:
            return {h - 1 - y, x};
        default:
            return {x, y};
        }
    }
    // Source starts at the first visible logical row. Stream writes along
    // the physical scanlines, even for a quarter-turn on a tall display.
    void blit(const Color *source, int top, int bottom) {
        if(!scan || top<0 || bottom>logicalH || bottom<=top)return;
        if(rot==0){
            if(stride==uint32_t(w)){
                memcpy(scan+size_t(top)*w,source,size_t(bottom-top)*w*sizeof(Color));
                return;
            }
            for(int y=top;y<bottom;y++)
                memcpy(scan+y*stride,source+(y-top)*w,w*sizeof(Color));
        }else if(rot==2){
            for(int y=top;y<bottom;y++){
                const Color *line=source+(y-top)*w;
                reverse_copy(line,line+w,scan+(h-1-y)*stride);
            }
        }else{
            // Small tiles reuse source cache lines and avoid walking the
            // full 3200-row source column for every pixel of the next row.
            constexpr int tile=32;
            for(int col=0;col<h;col+=tile){
                const int count=min(tile,h-col);
                for(int start=top;start<bottom;start+=tile){
                    const int end=min(bottom,start+tile);
                    for(int j=0;j<count;j++){
                        const Color *src=source+col+j;
                        if(rot==1){
                            auto dst=scan+(col+j)*stride+w-end;
                            for(int v=end-1;v>=start;--v)*dst++=src[(v-top)*h];
                        }else{
                            auto dst=scan+(h-1-col-j)*stride+start;
                            for(int v=start;v<end;++v)*dst++=src[(v-top)*h];
                        }
                    }
                }
            }
        }
    }
    void flush(int top=0,int bottom=-1) {
        top=clamp(top,0,logicalH);
        bottom=bottom<0?logicalH:min(bottom,logicalH);
        if(!scan || top>=bottom)return;
        blit(pixels.data()+size_t(top)*logicalW,top,bottom);
    }
    void box(int x, int y, int width, int height, Color color) {
        for (int j = max(y, 0); j < min(logicalH, y + height); j++) {
            int l = max(x, 0), r = min(x + width, logicalW);
            if (l < r)
                fill_n(pixels.data() + logicalW * j + l, r - l, color);
        }
    }
    void line(int x, int y, int X, int Y, int t, Color color) {
        int n = max({abs(x - X), abs(y - Y), 1});
        for (int i = 0; i <= n; i++)
            box(x + (X - x) * i / n - t / 2, y + (Y - y) * i / n - t / 2, t, t, color);
    }
    void rounded(Rect r, int radius, Color c) {
        if (r.w <= 0 || r.h <= 0)
            return;
        radius = clamp(radius, 0, min(r.w, r.h) / 2);
        box(r.x, r.y + radius, r.w, r.h - 2 * radius, c);
        for (int i = 0; i < radius; i++) {
            double d = radius - i - .5;
            int edge = radius - int(sqrt(radius * radius - d * d) + .5);
            for (int y : {r.y + i, r.y + r.h - 1 - i})
                box(r.x + edge, y, r.w - 2 * edge, 1, c);
        }
    }
    void disc(Rect r, int x, int y, int radius, Color c, bool rim = false) {
        for (int i = max(y - radius, r.y); i < min(y + radius, r.y + r.h); i++) {
            int half = int(sqrt(max(0, radius * radius - (y - i) * (y - i))));
            int l = max(r.x, x - half), right = min(r.x + r.w, x + half);
            if (!rim)
                box(l, i, right - l, 1, c);
            else if (right > l) {
                if (l == x - half)
                    box(l, i, 1, 1, c);
                if (right == x + half)
                    box(right - 1, i, 1, 1, c);
            }
        }
    }
    // Keep the logo and up to eight illustrations decoded, independent of the catalog size.
    struct ArtSlot {
        int id = -1;
        vector<Color> pixels;
    };
    array<ArtSlot, 9> decoded;
    size_t nextArt = 0;
    void picture(int id, Rect r) {
        if (id < 0 || size_t(id) >= std::size(artwork::assets) || r.w <= 0 || r.h <= 0)
            return;
        int sw = id == 8 ? 240 : 444, sh = id == 8 ? 240 : 336;
        auto found = find_if(decoded.begin(), decoded.end(),
                             [id](const ArtSlot &item) { return item.id == id; });
        if (found == decoded.end()) {
            size_t slot = id == 8 ? 8 : nextArt++ % 8;
            found = decoded.begin() + slot;
            found->id = -1;
        }
        auto &src = found->pixels;
        if (found->id != id) {
            src.resize(sw * sh);
            uLongf bytes = src.size() * sizeof(Color);
            auto asset = artwork::assets[id];
            if (uncompress(reinterpret_cast<Bytef *>(src.data()), &bytes, asset.data, asset.size) !=
                    Z_OK ||
                bytes != src.size() * sizeof(Color)) {
                src.clear();
                return;
            }
            found->id = id;
        }
        int w = min(r.w, r.h * sw / sh), h = min(r.h, r.w * sh / sw);
        int x = r.x + (r.w - w) / 2, y = r.y + (r.h - h) / 2;
        for (int v = 0; v < h; v++)
            for (int u = 0; u < w; u++) {
                if (x + u < 0 || y + v < 0 || x + u >= logicalW || y + v >= logicalH)
                    continue;
                Color srcPixel = src[(v * sh / h) * sw + u * sw / w];
                auto &dst = pixels[(y + v) * logicalW + x + u];
                dst = (srcPixel & 0xffffff) + mix(dst, 0, srcPixel >> 24);
            }
    }
    void icon(int x, int y, int r, int kind, Color ink) {
        int t = max(2, r / 7);
        auto stroke = [&](int u, int v, int a, int b) {
            line(x + u * r / 10, y + v * r / 10, x + a * r / 10, y + b * r / 10, t, ink);
        };
        auto rect = [&](int u, int v, int a, int b) {
            stroke(u, v, a, v);
            stroke(a, v, a, b);
            stroke(a, b, u, b);
            stroke(u, b, u, v);
        };
        if (kind == 21) { // Terminal
            rect(-11,-8,11,8);
            stroke(-7,-4,-3,0);
            stroke(-3,0,-7,4);
            stroke(1,4,7,4);
        } else if (kind == 20) { // Wi-Fi
            for (int radius : {6, 11, 16}) {
                for (int i = -44; i <= 44; i += 2) {
                    double a = i * 3.14159265 / 180;
                    box(x + int(r * radius * sin(a) / 10) - t / 2,
                        y + r * 8 / 10 - int(r * radius * cos(a) / 10), t, t, ink);
                }
            }
            stroke(-1, 7, 1, 7);
        } else if (kind == 15) { // copy
            rect(-4, -4, 9, 10);
            stroke(4, -7, 4, -10);
            stroke(4, -10, -10, -10);
            stroke(-10, -10, -10, 4);
            stroke(-10, 4, -7, 4);
        } else if (kind == 16) { // rename
            stroke(-10, 10, -8, 4);
            stroke(-8, 4, 6, -10);
            stroke(6, -10, 10, -6);
            stroke(10, -6, -4, 8);
            stroke(-4, 8, -10, 10);
            stroke(3, -7, 7, -3);
        } else if (kind == 17) { // owner
            for (int i = 0; i < 360; i += 4) {
                double a = i * 3.14159265 / 180;
                box(x + int(r * .47 * cos(a)), y - r / 2 + int(r * .47 * sin(a)), t, t, ink);
            }
            stroke(-9, 10, -7, 5);
            stroke(-7, 5, -3, 3);
            stroke(-3, 3, 3, 3);
            stroke(3, 3, 7, 5);
            stroke(7, 5, 9, 10);
        } else if (kind == 18) { // trash
            stroke(-10, -6, 10, -6);
            stroke(-3, -9, 3, -9);
            rect(-7, -6, 7, 10);
            stroke(-2, -2, -2, 6);
            stroke(2, -2, 2, 6);
        } else if (kind == 19) { // folder
            rect(-10, -5, 10, 8);
            stroke(-10, -5, -10, -9);
            stroke(-10, -9, -3, -9);
            stroke(-3, -9, 0, -5);
        } else if (kind == 11) {
            rect(-7, -10, 7, 10);
            stroke(0, -10, 0, -3);
            stroke(-7, -2, 7, -2);
        } else if (kind == 12) {
            rect(-10, -7, 10, 7);
            stroke(-2, -7, -2, 7);
            stroke(4, -7, 4, 7);
        } else if (kind == 13) {
            stroke(-6, 0, 6, 0);
            stroke(0, -6, 0, 6);
        } else if (kind == 14) {
            for (int i = 0; i < 360; i += 2) {
                double a = i * 3.14159265 / 180;
                box(x + int(r * .53 * cos(a)), y + int(r * .53 * sin(a)), t, t, ink);
            }
            for (int i = 0; i < 360; i += 45) {
                double a = i * 3.14159265 / 180;
                stroke(round(8 * cos(a)), round(8 * sin(a)), round(11 * cos(a)),
                       round(11 * sin(a)));
            }
        } else if (kind == 3) { // language
            for (int i = 0; i < 360; i++) {
                double a = i * 3.14159265 / 180;
                for (double scale : {1., .46})
                    box(x + round(scale * r * sin(a)) - t / 2, y - round(r * cos(a)) - t / 2, t, t,
                        ink);
            }
            stroke(-10, 0, 10, 0);
        } else if (kind == 4) { // automatic orientation
            rect(-4, -7, 4, 7);
            stroke(-10, 2, -10, -6);
            stroke(-10, -6, -6, -10);
            stroke(-6, -10, 1, -10);
            stroke(-10, 2, -8, 0);
            stroke(-10, 2, -12, 0);
            stroke(10, -2, 10, 6);
            stroke(10, 6, 6, 10);
            stroke(6, 10, -1, 10);
            stroke(10, -2, 8, 0);
            stroke(10, -2, 12, 0);
        } else if (kind == 5) {
            rect(-8, -1, 8, 10);
            stroke(0, 3, 0, 6);
            stroke(-5, -1, -5, -7);
            stroke(-5, -7, -2, -10);
            stroke(-2, -10, 2, -10);
            stroke(2, -10, 5, -7);
            stroke(5, -7, 5, -1);
        } else if (kind == 6) {
            rect(-12, -8, 12, 8);
            for (int j : {-4, 0})
                for (int i : {-8, -4, 0, 4, 8})
                    stroke(i, j, i + 1, j);
            stroke(-5, 4, 5, 4);
        } else if (kind == 7) {
            rect(-12, -9, 12, 9);
            stroke(-8, -4, -4, 0);
            stroke(-4, 0, -8, 4);
            stroke(0, 4, 6, 4);
        } else if (kind == 8) {
            stroke(-9, 0, 8, 0);
            stroke(-9, 0, -1, -8);
            stroke(-9, 0, -1, 8);
        } else if (kind == 9) {
            rect(-12, -6, 10, 6);
            stroke(13, -2, 13, 2);
        } else if (kind == 10) {
            stroke(-9, 0, 8, 0);
            stroke(8, 0, 0, -8);
            stroke(8, 0, 0, 8);
        } else if (kind == 0) {
            line(x, y - r, x, y + r, t, ink);
            line(x, y - r, x - r / 3, y - r * 2 / 3, t, ink);
            line(x, y - r, x + r / 3, y - r * 2 / 3, t, ink);
            for (int s : {-1, 1}) {
                line(x, y + r / 2, x + s * r * 2 / 3, y, t, ink);
                line(x + s * r * 2 / 3, y, x + s * r * 2 / 3, y - r / 3, t, ink);
            }
            box(x - t, y + r - t, t * 2, t * 2, ink);
        } else {
            for (int i = kind == 1 ? 0 : 40; i <= 320; i++) {
                double a = i * 3.14159265 / 180;
                box(x + round(r * sin(a)) - t / 2, y - round(r * cos(a)) - t / 2, t, t, ink);
            }
            if (kind == 1) {
                line(x - r, y - r, x - r * 2 / 3, y - r / 3, t, ink);
                line(x - r * 2 / 3, y - r / 3, x, y - r / 2, t, ink);
            } else
                line(x, y - r, x, y, t, ink);
        }
    }
    static unsigned next(string_view &s) {
        unsigned char b = s.front();
        s.remove_prefix(1);
        int n = b < 128 ? 0 : b < 224 ? 1 : b < 240 ? 2 : 3;
        unsigned c = n ? b & (63 >> n) : b;
        while (n-- && !s.empty()) {
            c = c * 64 + (s.front() & 63);
            s.remove_prefix(1);
        }
        return c;
    }
    // The boot font alone cannot shape or display every script. Match only
    // complete, pre-shaped UI labels, never translate arbitrary file contents.
    bool shapedLabel(string_view text, int x, int y, int size, Color ink, int space, int align) {
        auto run = i18n::mask(text);
        if (!run) return false;
        int w = run->width, h = run->height;
        if (run->offset > i18n::atlasOffset || run->size > i18n::atlasOffset-run->offset ||
            run->size%4 || w<1 || w>8192 || h<1 || h>128) return false;
        vector<unsigned char> alpha(w*h);
        int left = 0;
        for (unsigned i=0; i<run->size; i+=4) {
            auto entry = i18n::bitmap + run->offset + i;
            unsigned index = entry[0] + 256u*entry[1];
            if (index >= std::size(i18n::glyphs)) return false;
            const auto &glyph = i18n::glyphs[index];
            left += int8_t(entry[2]);
            int top = entry[3];
            if (left<0 || left+glyph.width>w || top+glyph.height>h ||
                glyph.offset+(glyph.width*glyph.height+3u)/4 > sizeof(i18n::bitmap)-i18n::atlasOffset)
                return false;
            auto bits = i18n::bitmap + i18n::atlasOffset + glyph.offset;
            for (int v=0,n=0;v<glyph.height;++v)
                for (int u=0;u<glyph.width;++u,++n) {
                    auto &a = alpha[(top+v)*w+left+u];
                    unsigned b = (bits[n/4] >> (2*(n%4))) & 3;
                    a += (b*(3-a)+1)/3;
                }
        }
        const int width = min({space, max(1,w*size/16), max(1,w*size/h)});
        const int height = max(1,h*width/w);
        x += (space-width)*align/2;
        y -= height/2;
        for (int row=0; row<height; ++row) {
            if (y+row<0 || y+row>=logicalH) continue;
            for (int col=0; col<width; ++col) {
                if (x+col<0 || x+col>=logicalW) continue;
                int i = (row*h/height)*w + col*w/width;
                unsigned a = alpha[i];
                auto &pixel = pixels[(y+row)*logicalW+x+col];
                auto blend = [&](int shift) {
                    return ((((ink >> shift) & 255)*a + ((pixel >> shift) & 255)*(3-a))/3)<<shift;
                };
                pixel = blend(0) | blend(8) | blend(16);
            }
        }
        return true;
    }
#include "i18n_panel.hpp"
    void text(string_view str, int x, int y, int size, Color ink, int space, int align = 0,
              bool bold = false) {
        if (space <= 0)
            return;
        if (catalogText(str, x, y, size, ink, space, align, bold)) return;
        int clipLeft = x, clipRight = x + space;
        auto paint = [&](bool draw) {
            auto s = str;
            int dx = 0;
            while (!s.empty()) {
                auto c = next(s);
                // Noto Sans in the initramfs has no symbols companion.
                if ((c >= 0x2190 && c <= 0x2193) || c == 0x2303 || c == 0x2713 || c == 0x25a1) {
                    if (draw) {
                        int cx = x + dx + size / 2, r = max(3, size * 35 / 100),
                            t = max(2, size / 11);
                        if (c == 0x2190 || c == 0x2192)
                            icon(cx, y, r, c == 0x2190 ? 8 : 10, ink);
                        else if (c == 0x2713) {
                            line(cx - r, y, cx - r / 4, y + r * 3 / 4, t, ink);
                            line(cx - r / 4, y + r * 3 / 4, cx + r, y - r, t, ink);
                        } else if (c == 0x25a1) {
                            for (int j : {-r, r}) {
                                line(cx + j, y - r, cx + j, y + r, t, ink);
                                line(cx - r, y + j, cx + r, y + j, t, ink);
                            }
                        } else {
                            int d = c == 0x2193 ? 1 : -1;
                            if (c != 0x2303)
                                line(cx, y - d * r, cx, y + d * r, t, ink);
                            line(cx, y + d * r, cx - r, y, t, ink);
                            line(cx, y + d * r, cx + r, y, t, ink);
                        }
                    }
                    dx += size;
                    continue;
                }
                if (FT_Load_Char(face, c, draw ? FT_LOAD_RENDER : FT_LOAD_DEFAULT))
                    continue;
                auto g = face->glyph;
                int advance = g->advance.x >> 6;
                if (bold && draw)
                    FT_GlyphSlot_Embolden(g);
                if (draw) {
                    auto &b = g->bitmap;
                    for (unsigned j = 0; j < b.rows; j++)
                        for (unsigned i = 0; i < b.width; i++) {
                            int u = x + dx + g->bitmap_left + i,
                                v = y + size * 36 / 100 - g->bitmap_top + j;
                            if (u < clipLeft || u >= clipRight || u < 0 || v < 0 || u >= logicalW ||
                                v >= logicalH)
                                continue;
                            unsigned a = b.buffer[j * b.pitch + i];
                            Color &p = pixels[v * logicalW + u];
                            auto blend = [&](int shift) {
                                return ((((ink >> shift) & 255) * a +
                                         ((p >> shift) & 255) * (255 - a)) /
                                        255)
                                       << shift;
                            };
                            p = blend(0) | blend(8) | blend(16);
                        }
                }
                dx += advance;
            }
            return dx;
        };
        int width;
        do {
            FT_Set_Pixel_Sizes(face, 0, size);
            width = paint(false);
            if (width <= space || size <= 9)
                break;
            size = max(9, min(size - 1, size * space / width));
        } while (true);
        x += (space - width) * align / 2;
        paint(true);
    }
};
extern "C" uint64_t storage(int available) {
    struct statvfs s{};
    if (statvfs(available >= 2 ? "/" : "/system", &s))
        return 0;
    return ((available & 1) ? s.f_bavail : s.f_blocks) * s.f_frsize;
}
extern "C" uint64_t stage_free() {
    struct statvfs s{};
    return statvfs("/stage", &s) ? 0 : uint64_t(s.f_bavail) * s.f_frsize;
}
