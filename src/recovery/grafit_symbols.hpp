// SPDX-License-Identifier: MIT
#pragma once
#include "panel.hpp"
#include FT_OUTLINE_H
#include <type_traits>

namespace grafit {
enum class Glyph {
    None,
    Wifi,
    Signal2,
    Signal1,
    WifiOff,
    Search,
    Bluetooth,
    BtLive,
    BtOff,
    Usb,
    Plug,
    Host,
    Pc,
    Ssh,
    Keyboard,
    Mouse,
    Pen,
    Torch,
    Rotate,
    Fixed,
    Sun,
    Lock,
    Open,
    Alert,
    Cpu,
    Memory,
    Storage,
    Reboot,
    Down,
    Battery,
    Bolt,
    Fast,
    Turbo,
    Hot,
    Cold,
    Pause,
    Cross,
    Check,
    Pulse,
    Up,
    Copy,
    Move,
    Backup,
    Download,
    Install,
    Verify,
    Repair,
    Archive,
    Update,
    Serial,
    Snapshot,
    Clean
};
// Fill contours in the same 24-unit design space for the bar, panel and lock screen.
// The existing FreeType renderer supplies coverage directly, without a temporary bitmap.
inline void symbol(Panel &p, Rect r, Glyph glyph, Color ink, Color paper, int level = -1) {
    const int side = min(r.w, r.h);
    if (side <= 0 || !p.lib)
        return;
    struct Point {
        double x, y;
        bool control = false;
    };
    struct Surface {
        Panel &panel;
        int left, top;
        Color color;
    } surface{p, r.x, r.y, ink};
    FT_Raster_Params params{};
    params.flags = FT_RASTER_FLAG_AA | FT_RASTER_FLAG_DIRECT | FT_RASTER_FLAG_CLIP;
    params.user = &surface;
    params.gray_spans = [](int y, int count, const FT_Span *spans, void *context) {
        auto &out = *static_cast<Surface *>(context);
        auto &panel = out.panel;
        int row = out.top + y;
        if (row < 0 || row >= panel.logicalH)
            return;
        for (int i = 0; i < count; ++i) {
            int x = out.left + spans[i].x;
            int stop = min(panel.logicalW, x + spans[i].len);
            for (int j = max(0, x); j < stop; ++j) {
                auto &dst = panel.pixels[row * panel.logicalW + j];
                dst = mix(dst, out.color, spans[i].coverage);
            }
        }
    };
    auto paint = [&](Color color, initializer_list<Point> points, int charge = -1) {
        if (charge == 0)
            return;
        FT_Outline outline{};
        FT_Vector vertices[32];
        remove_pointer_t<decltype(outline.tags)> tags[32];
        if (points.size() < 3 || points.size() > size(vertices))
            return;
        remove_pointer_t<decltype(outline.contours)> last = points.size() - 1;
        outline.n_contours = 1;
        outline.points = vertices;
        outline.tags = tags;
        outline.contours = &last;
        for (auto pt : points) {
            auto n = outline.n_points++;
            vertices[n] = {lround(pt.x * side * 64 / 24), lround(pt.y * side * 64 / 24)};
            tags[n] = pt.control ? FT_CURVE_TAG_CONIC : FT_CURVE_TAG_ON;
        }
        surface.color = color;
        // Battery shell runs from x=1 to x=20.5. Keep the terminal separate.
        int right = charge < 0 ? side : max(1, int(lround(side * (1 + 19.5 * charge / 100) / 24)));
        params.clip_box = {0, 0, right, side};
        FT_Outline_Render(p.lib, &outline, &params);
    };
    auto box = [&](Color c, double x, double y, double w, double h, double a = 0, int charge = -1) {
        const double b = x + w, e = y + h;
        if (a == 0)
            paint(c, {{x, y}, {b, y}, {b, e}, {x, e}}, charge);
        else
            paint(c,
                  {{x + a, y},
                   {b - a, y},
                   {b, y, true},
                   {b, y + a},
                   {b, e - a},
                   {b, e, true},
                   {b - a, e},
                   {x + a, e},
                   {x, e, true},
                   {x, e - a},
                   {x, y + a},
                   {x, y, true}},
                  charge);
    };
    auto dot = [&](Color c, double x, double y, double radius) {
        // Eight quadratic arcs give circular counters even in small badges.
        double k = radius * 0.414214, d = radius * 0.707107;
        paint(c, {{x + radius, y},
                  {x + radius, y + k, true},
                  {x + d, y + d},
                  {x + k, y + radius, true},
                  {x, y + radius},
                  {x - k, y + radius, true},
                  {x - d, y + d},
                  {x - radius, y + k, true},
                  {x - radius, y},
                  {x - radius, y - k, true},
                  {x - d, y - d},
                  {x - k, y - radius, true},
                  {x, y - radius},
                  {x + k, y - radius, true},
                  {x + d, y - d},
                  {x + radius, y - k, true}});
    };
    switch (glyph) {
    case Glyph::None:
        break;
    case Glyph::Wifi:
        paint(ink, {{1, 7}, {12, -1, true}, {23, 7}, {12.8, 20.5}, {12, 21.5, true}, {11.2, 20.5}});
        break;
    case Glyph::Signal2:
        paint(mix(paper, ink, 75),
              {{1, 7}, {12, -1, true}, {23, 7}, {12.8, 20.5}, {12, 21.5, true}, {11.2, 20.5}});
        paint(ink, {{4.4, 11.5},
                    {12, 6, true},
                    {19.6, 11.5},
                    {12.8, 20.5},
                    {12, 21.5, true},
                    {11.2, 20.5}});
        break;
    case Glyph::Signal1:
        paint(mix(paper, ink, 75),
              {{1, 7}, {12, -1, true}, {23, 7}, {12.8, 20.5}, {12, 21.5, true}, {11.2, 20.5}});
        paint(ink, {{7.7, 16},
                    {12, 12.8, true},
                    {16.3, 16},
                    {12.8, 20.5},
                    {12, 21.5, true},
                    {11.2, 20.5}});
        break;
    case Glyph::WifiOff:
        paint(ink, {{1, 7}, {12, -1, true}, {23, 7}, {12.8, 20.5}, {12, 21.5, true}, {11.2, 20.5}});
        paint(paper, {{0, 4}, {4, 0}, {24, 20}, {20, 24}});
        paint(ink, {{1, 3}, {3, 1}, {23, 21}, {21, 23}});
        break;
    case Glyph::Search:
        paint(ink, {{1, 7}, {12, -1, true}, {23, 7}, {12.8, 20.5}, {12, 21.5, true}, {11.2, 20.5}});
        dot(paper, 17, 16, 7);
        dot(ink, 17, 16, 4.8);
        paint(ink, {{19, 20}, {21, 18}, {24, 21}, {22, 23}});
        dot(paper, 17, 16, 2.25);
        break;
    case Glyph::Bluetooth:
        paint(ink, {{3.5, 6.5},
                    {5.5, 4.5},
                    {10.5, 9},
                    {10.5, 1},
                    {12.4, 1},
                    {19.5, 7.5},
                    {14.4, 12},
                    {19.5, 16.5},
                    {12.4, 23},
                    {10.5, 23},
                    {10.5, 15},
                    {5.5, 19.5},
                    {3.5, 17.5},
                    {9.5, 12}});
        paint(paper, {{13, 5}, {15.9, 7.5}, {13, 10}});
        paint(paper, {{13, 14}, {15.9, 16.5}, {13, 19}});
        break;
    case Glyph::BtLive:
        paint(ink, {{3.5, 6.5},
                    {5.5, 4.5},
                    {10.5, 9},
                    {10.5, 1},
                    {12.4, 1},
                    {19.5, 7.5},
                    {14.4, 12},
                    {19.5, 16.5},
                    {12.4, 23},
                    {10.5, 23},
                    {10.5, 15},
                    {5.5, 19.5},
                    {3.5, 17.5},
                    {9.5, 12}});
        paint(paper, {{13, 5}, {15.9, 7.5}, {13, 10}});
        paint(paper, {{13, 14}, {15.9, 16.5}, {13, 19}});
        dot(ink, 3, 12, 1.6);
        dot(ink, 20.5, 12, 1.6);
        break;
    case Glyph::BtOff:
        paint(ink, {{3.5, 6.5},
                    {5.5, 4.5},
                    {10.5, 9},
                    {10.5, 1},
                    {12.4, 1},
                    {19.5, 7.5},
                    {14.4, 12},
                    {19.5, 16.5},
                    {12.4, 23},
                    {10.5, 23},
                    {10.5, 15},
                    {5.5, 19.5},
                    {3.5, 17.5},
                    {9.5, 12}});
        paint(paper, {{13, 5}, {15.9, 7.5}, {13, 10}});
        paint(paper, {{13, 14}, {15.9, 16.5}, {13, 19}});
        paint(paper, {{0, 4}, {4, 0}, {24, 20}, {20, 24}});
        paint(ink, {{1, 3}, {3, 1}, {23, 21}, {21, 23}});
        break;
    case Glyph::Usb:
        paint(ink, {{10.6, 20}, {10.6, 6}, {7.5, 6}, {12, 0}, {16.5, 6}, {13.4, 6}, {13.4, 20}});
        paint(ink, {{5, 9}, {7.5, 9}, {7.5, 12}, {12, 14.5}, {12, 17.5}, {5, 13.5}});
        paint(ink, {{17, 8}, {19.5, 8}, {19.5, 12}, {12, 16}, {12, 13}, {17, 10.5}});
        dot(ink, 6.25, 9, 2.5);
        box(ink, 15.5, 5.5, 5.5, 5.5, 0.5);
        dot(ink, 12, 20, 3.5);
        break;
    case Glyph::Plug:
        box(ink, 6, 1, 3.5, 8, 1);
        box(ink, 14.5, 1, 3.5, 8, 1);
        paint(ink, {{4, 7},
                    {20, 7},
                    {20, 11},
                    {20, 17, true},
                    {14, 18},
                    {14, 23},
                    {10, 23},
                    {10, 18},
                    {4, 17, true},
                    {4, 11}});
        box(ink, 2, 7, 20, 3, 1);
        break;
    case Glyph::Host:
        box(ink, 1, 5, 22, 14, 3);
        box(paper, 4, 9, 16, 6, 1);
        box(ink, 6, 9, 12, 3);
        break;
    case Glyph::Pc:
        box(ink, 1, 2, 22, 16, 2);
        box(ink, 10, 17, 4, 4);
        box(ink, 6, 20, 12, 2.5, 1);
        box(paper, 3, 14, 18, 1.5, 0.5);
        break;
    case Glyph::Ssh:
        box(ink, 1, 3, 22, 17, 3);
        paint(paper, {{4, 8}, {6, 6}, {11, 11.5}, {6, 17}, {4, 15}, {7, 11.5}});
        box(paper, 12, 14, 7, 2.5, 0.75);
        break;
    case Glyph::Keyboard:
        box(ink, 1, 4, 22, 16, 2);
        box(paper, 4, 7, 2.5, 2.3, 0.4);
        box(paper, 8.5, 7, 2.5, 2.3, 0.4);
        box(paper, 13, 7, 2.5, 2.3, 0.4);
        box(paper, 17.5, 7, 2.5, 2.3, 0.4);
        box(paper, 4, 11, 2.5, 2.3, 0.4);
        box(paper, 8.5, 11, 2.5, 2.3, 0.4);
        box(paper, 13, 11, 2.5, 2.3, 0.4);
        box(paper, 17.5, 11, 2.5, 2.3, 0.4);
        box(paper, 6, 15, 12, 2, 0.7);
        break;
    case Glyph::Mouse:
        box(ink, 4, 1, 16, 22, 8);
        box(paper, 10.5, 4, 3, 6, 1.5);
        break;
    case Glyph::Pen:
        paint(ink, {{2, 22}, {3, 16.5}, {14.5, 5}, {19, 9.5}, {7.5, 21}});
        paint(ink, {{16, 3.5},
                    {18, 1.5},
                    {19, 0.5, true},
                    {20.5, 2},
                    {22, 3.5},
                    {23.5, 5, true},
                    {22.5, 6},
                    {20.5, 8}});
        break;
    case Glyph::Torch:
        box(ink, 4, 1, 16, 4, 1);
        paint(ink, {{4, 7},
                    {20, 7},
                    {16, 13},
                    {16, 21},
                    {16, 23, true},
                    {14, 23},
                    {10, 23},
                    {8, 23, true},
                    {8, 21},
                    {8, 13}});
        box(paper, 10.5, 12, 3, 5, 1.5);
        break;
    case Glyph::Rotate:
        paint(ink, {{1, 11},
                    {1, 3},
                    {3, 5},
                    {6, 1, true},
                    {12, 1},
                    {12, 4},
                    {8, 4, true},
                    {5.2, 7},
                    {9, 11}});
        paint(ink, {{23, 13},
                    {23, 21},
                    {21, 19},
                    {18, 23, true},
                    {12, 23},
                    {12, 20},
                    {16, 20, true},
                    {18.8, 17},
                    {15, 13}});
        paint(ink, {{4, 15}, {15, 4}, {20, 9}, {9, 20}});
        break;
    case Glyph::Fixed:
        box(ink, 4, 1, 16, 22, 3);
        box(paper, 7, 10, 10, 7, 1);
        box(paper, 8.5, 5, 7, 7, 3.5);
        box(ink, 10.5, 7, 3, 3, 1);
        box(paper, 10, 19, 4, 1.5, 0.5);
        break;
    case Glyph::Sun:
        dot(ink, 12, 12, 6.1);
        paint(ink, {{20, 10.75}, {23.5, 10.75}, {23.5, 13.25}, {20, 13.25}});
        paint(ink, {{18.5, 16.75}, {21, 19.25}, {19.25, 21}, {16.75, 18.5}});
        paint(ink, {{13.25, 20}, {13.25, 23.5}, {10.75, 23.5}, {10.75, 20}});
        paint(ink, {{7.25, 18.5}, {4.75, 21}, {3, 19.25}, {5.5, 16.75}});
        paint(ink, {{4, 13.25}, {0.5, 13.25}, {0.5, 10.75}, {4, 10.75}});
        paint(ink, {{5.5, 7.25}, {3, 4.75}, {4.75, 3}, {7.25, 5.5}});
        paint(ink, {{10.75, 4}, {10.75, 0.5}, {13.25, 0.5}, {13.25, 4}});
        paint(ink, {{16.75, 5.5}, {19.25, 3}, {21, 4.75}, {18.5, 7.25}});
        break;
    case Glyph::Lock:
        box(ink, 5, 1, 14, 15, 7);
        box(paper, 8.2, 4.2, 7.6, 10, 3.8);
        box(ink, 3, 9, 18, 13, 2.5);
        dot(paper, 12, 14, 2);
        box(paper, 11, 14, 2, 4, 1);
        break;
    case Glyph::Open:
        box(ink, 5, 1, 14, 15, 7);
        box(paper, 8.2, 4.2, 7.6, 10, 3.8);
        box(paper, 14, 5.5, 7, 6.5);
        box(ink, 3, 9, 18, 13, 2.5);
        dot(paper, 12, 14, 2);
        box(paper, 11, 14, 2, 4, 1);
        break;
    case Glyph::Alert:
        paint(ink, {{10.2, 3},
                    {12, 0, true},
                    {13.8, 3},
                    {23, 19},
                    {24, 22, true},
                    {21, 22},
                    {3, 22},
                    {0, 22, true},
                    {1, 19}});
        box(paper, 10.6, 8, 2.8, 7, 1);
        dot(paper, 12, 18, 1.5);
        break;
    case Glyph::Cpu:
        box(ink, 4, 4, 16, 16, 2);
        box(ink, 7, 1, 3, 5, 1);
        box(ink, 7, 18, 3, 5, 1);
        box(ink, 1, 7, 5, 3, 1);
        box(ink, 18, 7, 5, 3, 1);
        box(ink, 14, 1, 3, 5, 1);
        box(ink, 14, 18, 3, 5, 1);
        box(ink, 1, 14, 5, 3, 1);
        box(ink, 18, 14, 5, 3, 1);
        box(paper, 7, 7, 10, 10, 1);
        box(ink, 9, 9, 6, 6, 1);
        break;
    case Glyph::Memory:
        box(ink, 1, 5, 22, 13, 2);
        box(ink, 3.5, 16, 2.3, 5, 0.5);
        box(ink, 8.5, 16, 2.3, 5, 0.5);
        box(ink, 13.5, 16, 2.3, 5, 0.5);
        box(ink, 18.5, 16, 2.3, 5, 0.5);
        box(paper, 4, 8, 1.7, 6, 0.45);
        box(paper, 9, 8, 1.7, 6, 0.45);
        box(paper, 14, 8, 1.7, 6, 0.45);
        box(paper, 19, 8, 1.7, 6, 0.45);
        break;
    case Glyph::Storage:
        paint(ink,
              {{1, 12}, {4, 4}, {4, 3, true}, {6, 3}, {18, 3}, {20, 3, true}, {20, 4}, {23, 12}});
        box(ink, 1, 13.5, 22, 7.5, 1.5);
        dot(paper, 5, 17.3, 1.35);
        box(paper, 9, 16.2, 9, 2, 1);
        break;
    case Glyph::Reboot:
        dot(ink, 12, 13, 10);
        dot(paper, 12, 13, 6.5);
        box(paper, 8, 0, 8, 12);
        box(ink, 10.25, 1, 3.5, 12, 1.75);
        break;
    case Glyph::Down:
        paint(ink, {{2, 8}, {5, 5}, {12, 12}, {19, 5}, {22, 8}, {12, 18}});
        break;
    case Glyph::Battery:
        box(mix(paper, ink, 75), 1, 5, 19.5, 14, 3);
        box(ink, 21.75, 9, 2.25, 6, 1);
        box(ink, 1, 5, 19.5, 14, 3, clamp(level, 0, 100));
        break;
    case Glyph::Bolt:
        paint(ink, {{13, 1}, {20, 1}, {14, 9}, {21, 9}, {7, 24}, {10, 14}, {3, 14}});
        break;
    case Glyph::Fast:
        paint(ink, {{7, 3}, {13, 3}, {8, 10}, {12, 10}, {1, 22}, {5, 14}, {1, 14}});
        paint(ink, {{18, 3}, {24, 3}, {19, 10}, {23, 10}, {12, 22}, {16, 14}, {12, 14}});
        break;
    case Glyph::Turbo:
        paint(ink, {{1, 3}, {7, 3}, {14, 12}, {7, 21}, {1, 21}, {7, 12}});
        paint(ink, {{11, 3}, {17, 3}, {24, 12}, {17, 21}, {11, 21}, {17, 12}});
        break;
    case Glyph::Hot:
        paint(ink, {{8, 13},
                    {8, 5},
                    {8, 1, true},
                    {12, 1},
                    {16, 1, true},
                    {16, 5},
                    {16, 13},
                    {21, 22, true},
                    {12, 23},
                    {3, 22, true},
                    {8, 13}});
        box(paper, 10.75, 4, 2.5, 13, 1);
        dot(paper, 12, 17.5, 2.5);
        break;
    case Glyph::Cold:
        paint(ink, {{10.4, 0}, {13.6, 0}, {13.6, 24}, {10.4, 24}});
        paint(ink, {{1, 7}, {3, 4}, {23, 17}, {21, 20}});
        paint(ink, {{1, 17}, {21, 4}, {23, 7}, {3, 20}});
        paint(ink, {{6, 2}, {9, 1}, {12, 5}, {15, 1}, {18, 2}, {12, 9}});
        paint(ink, {{6, 22}, {9, 23}, {12, 19}, {15, 23}, {18, 22}, {12, 15}});
        break;
    case Glyph::Pause:
        box(ink, 4, 3, 6, 18, 1.5);
        box(ink, 14, 3, 6, 18, 1.5);
        break;
    case Glyph::Cross:
        paint(ink, {{2, 5}, {5, 2}, {22, 19}, {19, 22}});
        paint(ink, {{2, 19}, {19, 2}, {22, 5}, {5, 22}});
        break;
    case Glyph::Check:
        paint(ink, {{1, 12}, {4.5, 8.5}, {9.5, 13.5}, {20, 3}, {23.5, 6.5}, {9.5, 21}});
        break;
    case Glyph::Pulse:
        paint(ink, {{0, 10},
                    {5, 10},
                    {9, 0},
                    {15, 16},
                    {17, 10},
                    {24, 10},
                    {24, 14},
                    {20, 14},
                    {15, 24},
                    {9, 9},
                    {7, 14},
                    {0, 14}});
        break;
    case Glyph::Up:
        paint(ink, {{12, 2}, {22, 12}, {16, 12}, {16, 22}, {8, 22}, {8, 12}, {2, 12}});
        break;
    case Glyph::Copy:
        box(ink, 2, 1, 15, 17, 2);
        box(paper, 5, 5, 16, 16, 2);
        box(ink, 7, 7, 15, 16, 2);
        break;
    case Glyph::Move:
        paint(ink, {{1, 5},
                    {1, 3, true},
                    {3, 3},
                    {9, 3},
                    {12, 6},
                    {20, 6},
                    {22, 6, true},
                    {22, 8},
                    {22, 20},
                    {22, 21, true},
                    {20, 21},
                    {3, 21},
                    {1, 21, true},
                    {1, 19}});
        paint(paper, {{6, 12}, {13, 12}, {13, 9}, {19, 13.5}, {13, 18}, {13, 15}, {6, 15}});
        break;
    case Glyph::Backup:
        dot(ink, 7, 15, 6);
        dot(ink, 12, 11, 8);
        dot(ink, 18, 15, 5.5);
        box(ink, 7, 12, 11, 9);
        paint(paper, {{6, 14}, {12, 8}, {18, 14}, {14, 14}, {14, 22}, {10, 22}, {10, 14}});
        break;
    case Glyph::Download:
        paint(ink, {{9, 2}, {15, 2}, {15, 10}, {21, 10}, {12, 19}, {3, 10}, {9, 10}});
        box(ink, 2, 20, 20, 3, 1);
        break;
    case Glyph::Install:
        paint(ink, {{2, 6.5}, {12, 1}, {22, 6.5}, {12, 12}});
        paint(ink, {{2, 8.5}, {11, 13.5}, {11, 23}, {2, 18}});
        paint(ink, {{13, 13.5}, {22, 8.5}, {22, 18}, {13, 23}});
        paint(paper, {{6, 3}, {8, 2}, {19, 8}, {17, 9}});
        break;
    case Glyph::Verify:
        paint(ink, {{2, 5}, {12, 1}, {22, 5}, {22, 19, true}, {12, 23}, {2, 19, true}, {2, 5}});
        paint(paper, {{5.5, 12}, {7.5, 10}, {10.5, 13}, {16.5, 7}, {18.5, 9}, {10.5, 17}});
        break;
    case Glyph::Repair:
        paint(ink, {{11, 10},
                    {9, 1, true},
                    {19, 1},
                    {15, 5},
                    {19, 9},
                    {23, 5},
                    {23, 15, true},
                    {14, 13},
                    {6, 22},
                    {4, 24, true},
                    {2, 22},
                    {0, 20, true},
                    {2, 18}});
        dot(paper, 4.5, 19.5, 1.2);
        break;
    case Glyph::Archive:
        box(ink, 1, 3, 22, 5, 1);
        box(ink, 3, 9.5, 18, 12.5, 1.5);
        box(paper, 8, 12, 8, 2.5, 0.8);
        break;
    case Glyph::Update:
        paint(ink, {{2, 11},
                    {4, 0, true},
                    {14, 2},
                    {17, 2, true},
                    {19, 5},
                    {22, 2},
                    {22, 11},
                    {13, 11},
                    {16, 8},
                    {9, 2, true},
                    {6, 11}});
        paint(ink, {{22, 13},
                    {20, 24, true},
                    {10, 22},
                    {7, 22, true},
                    {5, 19},
                    {2, 22},
                    {2, 13},
                    {11, 13},
                    {8, 16},
                    {15, 22, true},
                    {18, 13}});
        break;
    case Glyph::Serial:
        paint(ink, {{1, 9},
                    {5, 9},
                    {5, 3},
                    {13.5, 3},
                    {13.5, 17},
                    {16, 17},
                    {16, 9},
                    {23, 9},
                    {23, 12},
                    {19, 12},
                    {19, 20},
                    {10.5, 20},
                    {10.5, 6},
                    {8, 6},
                    {8, 12},
                    {1, 12}});
        break;
    case Glyph::Snapshot:
        paint(ink, {{1, 8},
                    {1, 6, true},
                    {3, 6},
                    {6, 6},
                    {8, 3},
                    {16, 3},
                    {18, 6},
                    {21, 6},
                    {23, 6, true},
                    {23, 8},
                    {23, 19},
                    {23, 21, true},
                    {21, 21},
                    {3, 21},
                    {1, 21, true},
                    {1, 19}});
        dot(paper, 12, 13, 5.4);
        dot(ink, 12, 13, 3.3);
        break;
    case Glyph::Clean:
        box(ink, 3, 4, 18, 3, 1);
        box(ink, 8, 1, 8, 4, 1);
        paint(ink, {{5, 8.5}, {19, 8.5}, {18, 22}, {6, 22}});
        box(paper, 8.5, 11, 2, 8, 0.5);
        box(paper, 13.5, 11, 2, 8, 0.5);
        break;
    }
}
} // namespace grafit
