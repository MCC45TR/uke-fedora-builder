// SPDX-License-Identifier: MIT
// Standalone Recovery navigation.
Color bg, fg, blue, red, muted, rule, cell, alt, ink, mint;
static constexpr Color accent[] = {0x83dfaa, 0x8ec8ff, 0xffce7d, 0xff9eaa,
                                   0x84deeb, 0xaebcff, 0xffad7d, 0xcca8ff};
int section = -1, scale = 10, tapX = -1, gesture = -1, idle = 60, privateIdle = 90;
bool keyboardCollapsed=false;
int accentChoice=0;
int screenSeconds = 60, manualBrightness = -1;
bool light = false, mouse = false, hardwareKeyboard = false, focus = false, login = true,
     hidden = true, readOnly = true;
bool ctrlLatch = false, altLatch = false, physicalAlt = false;
int left = 0, bar = 0, bottom = 0;
bool vertical = false;
Page destination = Home, returnTo = Home;
string info;
grafit::Health health{};
grafit::Diagnostics diag{};
int qrIndex = 0, logOffset = 0;
bool previousBoot = false, liveLog = false;
int recordMask = 11;
bool showingAuth = false;
Rect pageArea{};
int u(int dp) const { return max(1, int((int64_t(dp) * min(W, H) * scale + 4270) / 8540)); }
string L(string_view tur, string_view eng) const { return string(tr ? tur : locale->lookup(eng)); }
void theme() {
    bg = light ? 0xf1f1f2 : 0x191a1c;
    fg = light ? 0x1c1c1f : 0xf4f4f6;
    muted = light ? 0x55565e : 0xc2c3ca;
    rule = light ? 0xc7c7cb : 0x414247;
    cell = light ? 0xffffff : 0x26272a;
    alt = light ? 0xe3e3e7 : 0x333438;
    ink = light ? 0xffffff : 0x191a1c;
    mint = light ? 0x177153 : 0x89d9b3;
    red = light ? 0xad3041 : 0xffacac;
    blue = section >= 0 ? accent[section] : 0xe1e3e9;
    if (light)
        blue = section >= 0 ? mix(blue, 0, 122) : 0x35363b;
    if(accentChoice) blue=light?mix(accent[accentChoice-1],0,122):accent[accentChoice-1];
}
void hit(Rect r, int id, string value = {}) {
    if (id <= 0)
        return;
    if (focus && selection == int(buttons.size())) {
        int w = u(2);
        p.box(r.x, r.y, r.w, w, blue);
        p.box(r.x, r.y + r.h - w, r.w, w, blue);
        p.box(r.x, r.y, w, r.h, blue);
        p.box(r.x + r.w - w, r.y, w, r.h, blue);
    }
    buttons.push_back({r.x, r.y, r.w, r.h, id, std::move(value)});
}
bool rightToLeft() const { return i18n::rtl(localeCode()); }
int readingColumn(int i,int n) const { return rightToLeft()?n-1-i:i; }
void label(Rect r, string_view str, int dp, Color c, int align = 0) {
    if (r.w > 0 && r.h > 0 && !str.empty())
        p.text(str, r.x, r.y + r.h / 2, min(u(dp), r.h * 9 / 10), c, r.w, rightToLeft() ? 2-align : align, dp >= 20);
}
void panel(Rect r, Color c) { p.rounded(r, u(14), c); }
void chip(Rect r, int id, string_view title, bool active = false) {
    p.rounded(r, u(10), active ? blue : alt);
    label(r.pad(u(8), 0), title, 18, active ? ink : id ? fg : muted, 1);
    hit(r, id);
}
void card(Rect r, int id, string_view title, string_view sub = "", int icon = -1,
          bool active = false) {
    if (active) {
        panel(r, blue);
        panel(r.pad(u(2), u(2)), mix(cell, blue, 26));
    } else
        panel(r, cell);
    Rect a = r.pad(min(u(21), r.w / 12), min(u(9), r.h / 9));
    if (icon >= 0) {
        int width = min({a.h * 4 / 3, a.w / 3, u(106)});
        int gap = min(u(14), a.w / 20);
        p.picture(icon, {rightToLeft()?a.x+a.w-width:a.x, a.y, width, a.h});
        if(!rightToLeft())a.x += width + gap;
        a.w -= width + gap;
    }
    if (id) {
        p.text(rightToLeft()?"‹":"›", rightToLeft()?a.x:a.x + a.w - u(16), a.y + a.h / 2, u(27), blue, u(16));
        if(rightToLeft())a.x+=u(21);
        a.w -= u(21);
    }
    int h = min(a.h, u(69));
    Rect text = {a.x, a.y + (a.h - h) / 2, a.w, h};
    label(sub.empty() ? text : text.cell(0, 0, 1, 2), title, 21, active ? blue : fg);
    label(text.cell(0, 1, 1, 2), sub, 17, muted);
    hit(r, id);
}
// Match the home tile artwork. Short cells keep a horizontal caption.
void illustratedTile(Rect r, int id, string_view title, string_view sub, int icon,
                     bool active = false) {
    if (r.h < u(146) || r.w > 3 * r.h) {
        card(r, id, title, sub, icon, active);
        return;
    }
    Rect body = active ? r.pad(u(2), u(2)) : r;
    if (active)
        panel(r, blue);
    panel(body, active ? mix(cell, blue, 26) : cell);
    int caption = min(u(74), body.h * 41 / 100);
    Rect art{body.x, body.y, body.w, body.h - caption};
    Color tint = mix(cell, blue, active ? 42 : 21);
    panel(art, tint);
    p.box(art.x, art.y + art.h / 2, art.w, art.h - art.h / 2, tint);
    int cx = art.x + art.w / 2, cy = art.y + art.h / 2;
    int radius = min(art.w * 40 / 100, art.h * 88 / 100);
    p.disc(art, cx, cy, radius, mix(tint, blue, 38), true);
    p.disc(art, cx, cy, radius * 7 / 10, mix(tint, blue, 20));
    p.picture(icon, art.pad(art.w / 6, art.h / 14));
    int pad = min(u(16), body.w / 14);
    Rect cap{body.x + pad, art.y + art.h + caption / 14, body.w - pad * 2, caption * 6 / 7};
    label(cap.cell(0, 0, 1, 2), title, 21, fg);
    label(cap.cell(0, 1, 1, 2), sub, 17, muted);
    p.text(rightToLeft()?"‹":"›", rightToLeft()?art.x:art.x + art.w - pad * 2, art.y + pad * 3 / 2, u(25), blue, pad * 2, 1);
    hit(r, id);
}
void rowInfo(Rect r, string_view key, string_view value) {
    label(r.cell(readingColumn(0,2), 0, 2, 1), key, 18, muted);
    label(r.cell(readingColumn(1,2), 0, 2, 1), value, 19, fg, 2);
    p.box(r.x, r.y + r.h - 1, r.w, 1, rule);
}
void heading(string_view title, int trailing = 0) {
    int h = min(u(82), H / 10);
    Rect back{rightToLeft()?W-left-u(52):left, bar, u(52), h};
    if(rightToLeft())p.text("›",back.x,bar+h/2,u(34),blue,back.w,1);
    else p.icon(left + u(16), bar + h / 2, u(12), 8, blue);
    hit(back, Back);
    label({left + (rightToLeft() ? trailing : back.w), bar,
           W - left * 2 - back.w - trailing, h}, title, 34, fg);
    pageArea = {left, bar + h, W - left * 2, bottom - bar - h - u(16)};
}
Rect content() const { return pageArea; }
#include "grafit_status.hpp"
string versionText() const {
    return health.kernel +
           (health.channel.empty() || health.channel == "—" ? "" : " · " + health.channel);
}
string slotLabel() const { return slot == 1 ? "A" : slot == 2 ? "B" : "—"; }
void home() {
    section = -1;
    theme();
    int top = bar + (vertical ? u(18) : u(21));
    int dh = vertical ? min(u(145), H / 8) : min(u(69), H / 11);
    Rect dash{left, top, W - left * 2, dh};
    auto stat = [&](int i, const string &key, const string &value) {
        int n = vertical ? 2 : 4;
        Rect a = dash.cell(readingColumn(i%n,n), i / n, n, 4 / n, vertical ? u(11) : 0);
        if (readingColumn(i%n,n))
            p.box(a.x, a.y, max(1, u(1)), a.h, rule);
        if (readingColumn(i%n,n)) {
            int d = min(a.w / 12, u(22));
            a.x += d;
            a.w -= d;
        }
        a.w -= u(14);
        label(a.cell(0, 0, 1, 2), key, 20, fg);
        if (i != 2)
            label(a.cell(0, 1, 1, 2), value, 16, muted);
        else {
            int y = a.y + a.h * 3 / 4;
            p.rounded({a.x, y, a.w, u(7)}, u(3), rule);
            if (total > 0)
                p.rounded({a.x, y, int(int64_t(a.w) * clamp(used, 0, total) / total), u(7)}, u(3),
                          muted);
        }
    };
    stat(0, b ? product_name() : "POCO Pad X1",
         health.os + " · " + L("Yuva ", "Slot ") + slotLabel());
    stat(1, versionText(), L("Yerelde ", "Local ") + lastKernel());
    stat(2,
         total
             ? to_string(max(0, total - used)) + " / " + to_string(total) + L(" GB boş", " GB free")
             : L("Depolama —", "Storage —"),
         "");
    stat(3, "CPU " + health.cpu + "   GPU " + health.gpu,
         health.installAge + L(" · Kurulumdan beri", " · Since install"));
    string titles[] = {L("Dosyalar", "Files"), L("Bağlantılar", "Connections"),
        L("Yedekleme", "Backup"), L("Sistem sağlığı", "System health"),
        L("Tanılama", "Diagnostics"), L("Onarım", "Repair"),
        L("Sistem ve disk", "System and disk"), L("Ayarlar", "Settings")};
    string subs[] = {L("Klasörler ve izinler", "Folders and permissions"),
        L("USB, Wi-Fi ve SSH", "USB, Wi-Fi and SSH"),
        L("USB ve anlık görüntüler", "USB and snapshots"),
        L("Pil, sıcaklık ve depolama", "Battery, thermals and storage"),
        L("Açılış ve hata kayıtları", "Boot and error logs"),
        L("Fedora, disk ve terminal", "Fedora, disk and terminal"),
        L("Kurulum ve bölümleme", "Installation and partitioning"),
        L("Ekran, güvenlik ve giriş", "Display, security and input")};
    int start = top + dh + u(24);
    Rect area{left, start, W - 2 * left, bottom - start - u(22)};
    int n = vertical ? 2 : 4;
    for (int i = 0; i < 8; i++) {
        Rect a = area.cell(readingColumn(i%n,n), i / n, n, 8 / n, u(15));
        int caption = min(u(86), a.h * 42 / 100);
        Rect art{a.x, a.y, a.w, a.h - caption};
        Color tint = mix(cell, accent[i], light ? 60 : 23);
        p.rounded(a, u(16), cell);
        p.rounded(art, u(16), tint);
        p.box(art.x, art.y + art.h / 2, art.w, art.h - art.h / 2, tint);
        int cx = a.x + a.w / 2, cy = a.y + art.h / 2;
        p.disc(art, cx, cy, a.w * 42 / 100, mix(tint, accent[i], 36), true);
        p.disc(art, cx, cy, a.w * 29 / 100, mix(tint, accent[i], 20));
        p.picture(i, art.pad(a.w / 5, art.h * 7 / 100));
        int corner = min(u(27), a.w / 10);
        Color c = light ? mix(accent[i], 0, 110) : accent[i];
        if ((i != 0 && i != 4) || sessionLive)
            p.text(rightToLeft()?"‹":"›", rightToLeft()?a.x+corner/2:a.x + a.w - corner * 3 / 2, a.y + corner, corner, c, corner, 1);
        else
            p.icon(rightToLeft()?a.x+corner:a.x + a.w - corner, a.y + corner, corner / 3, 5, c);
        int pad = min(u(21), a.w / 14);
        Rect cap{a.x + pad, a.y + art.h + caption / 10, a.w - pad * 2, caption * 8 / 10};
        label(cap.cell(0, 0, 1, 2), titles[i], 23, fg);
        label(cap.cell(0, 1, 1, 2), subs[i], 17, muted);
        hit(a, ToolFirst + i);
    }
    for (int i = 0; i < 4; ++i)
        hit(dash.cell(readingColumn(i%n,n), i / n, n, 4 / n, vertical ? u(11) : 0),
            array{int(SettingsFirst + 7), int(KernelInfo), int(HealthStorage), int(HealthThermal)}[i]);
}
void foot() {
    int h = H - bottom;
    p.box(left, bottom, W - left * 2, max(1, u(1)), rule);
    if(page==Manager)return;
    auto button = [&](int id, string title, bool active = false) {
        int w = min(W * 37 / 100, u(301)), height = min(h * 76 / 100, u(58));
        chip({rightToLeft()?left:W - left - w, bottom + (h - height) / 2, w, height}, id, title, active);
    };
    Rect a{rightToLeft()?W-W/2-left:left, bottom, W / 2, h};
    if (page == Home) {
        int n = encrypted ? 4 : 3;
        Rect l{rightToLeft()?W-W*54/100-left:left, bottom, W * 54 / 100, h};
        auto shortcut = [&](int i, int id, int icon, string title) {
            Rect r = l.cell(readingColumn(i,n), 0, n, 1, u(8));
            int side = min(u(36), r.w / 4);
            int iconX=rightToLeft()?r.x+r.w-side:r.x;
            if (id == ScreenLock)
                grafit::symbol(p, {iconX, r.y + (r.h - side * 2 / 3) / 2, side * 2 / 3, side * 2 / 3},
                               G::Lock, muted, bg);
            else
                p.icon(iconX + side / 3, r.y + r.h / 2, side / 4, icon, muted);
            hit(r, id);
            if(!rightToLeft())r.x += side;
            r.w -= side;
            label(r, title, 18, muted);
        };
        shortcut(0, ScreenLock, 5, L("Kilitle", "Lock"));
        shortcut(1, ChrootPage, 21, L("Terminal", "Terminal"));
        shortcut(2, SlotMenu, 12, L("Açılış", "Boot"));
        if (encrypted)
            shortcut(3, Decrypt, 1, L("Kilidi aç", "Unlock"));
        button(Reboot, L("Yeniden başlat", "Restart"), true);
    } else {
        if(entryPage())
            chip(a.cell(0,0,2,1).pad(0,u(6)),3100,keyboardVisible()?L("Klavyeyi gizle","Hide keyboard"):L("Klavye","Keyboard"));
        else if (jobRunning())
            chip(a.cell(0, 0, 2, 1), ScreenLock, L("İlerlemeyi kilitle", "Lock and monitor"));
        else
            label(a,
                  page == Planner ? L("Bağımsız Recovery", "Standalone Recovery")
                  : (serialLive || netFd>=0)
                      ? string(serialLive ? "USB ACM" : "") + (serialLive && netFd>=0 ? " · " : "") +
                        (netFd>=0 ? (offlineFiles?L("Çevrimdışı","Offline"):L("Ağ açık","Network active")) : "") + (remoteInfo.empty() ? "" : " · SSH")
                  : (netPage(page) || authenticated() || page == Terminal || page == Sharing)
                      ? L("Yönetici oturumu", "Administrator session")
                      : "Uke Recovery   ·   3.22.1",
                  17, muted);
        if (page == Terminal)
            button(Back, L("Oturumu kapat", "Close terminal"));
        else if (page == Settings)
            button(ToHome, L("Bitti", "Done"), true);
        else if (page == Sharing)
            button(Stop, string(t("Stop sharing")), true);
        else if (page == Auth || page == EditName || page == WifiKey)
            button(Back, L("Vazgeç", "Cancel"));
        else if (page == Transfer) {
            if(operation<23)button(CancelCopy,L("Durdur","Stop"));
        }
        else
            button(ToHome, L("Ana ekran", "Home"));
    }
}
// Rebuild only a blank login page or the public dashboard. Never unmask the
// previous screen or an entered password during a transition.
void blankLogin(){
    auto old=page;
    int saved=request, savedUser=user, savedError=error;
    auto oldDestination=destination;
    page=Auth;request=FileAuth;destination=Home;user=error=0;
    banner();inputDraw();foot();keyboardPopup();
    page=old;request=saved;destination=oldDestination;user=savedUser;error=savedError;
    buttons.clear();
}
void motionTick(Clock::time_point now){
    if(animationFrame==Clock::time_point{}||now<animationFrame)return;
    animationFrame={};
    auto advance=[&](Clock::time_point &start,double &progress,int ms){
        if(start==Clock::time_point{})return;
        double x=clamp(duration<double,milli>(now-start).count()/ms,0.,1.);
        progress=1.-(1.-x)*(1.-x)*(1.-x);
        if(x>=1)start={};
        else animationFrame=now+milliseconds(1000/max(60,int(p.mode.vrefresh)));
        dirty=true;
    };
    advance(entered,titleProgress,210);
    advance(unlockStart,unlockProgress,315);
}
// The scanout buffer can receive rows directly from two static canvases.
// One extra canvas exists only during a gesture. The login canvas is
// always rebuilt empty, never copied from a password entry screen.
enum class Layer { None, Shade, Lock, Open };
Layer layer=Layer::None;
vector<Color> plane;
int layerRotation=-1,layerScale=0,edge=0;
bool layerReady=false;
void dropLayer(){
    layer=Layer::None;
    edge=0;
    vector<Color>().swap(plane);
}
Layer wantedLayer()const{
    if(!p.scan || jobLocked || backlightOff || (statusOpen&&!shadeClosing) || mouse || len || colorTest>=0)
        return Layer::None;
    if(page==LockedScreen && lockLift>0)return Layer::Lock;
    if(page==Home && unlockStart!=Clock::time_point{})return Layer::Open;
    if(shadeStart>=0 && shadePull>0 && !entryPage())return Layer::Shade;
    return Layer::None;
}
bool presentLayer(bool make){
    auto next=wantedLayer();
    if(layer!=next || layerRotation!=p.rot || layerScale!=scale){
        if(layer!=Layer::None)dropLayer();
    }
    if(next==Layer::None || (!make && layer==Layer::None))return false;
    if(layer==Layer::None){
        layer=next;layerRotation=p.rot;layerScale=scale;
        layerReady=lockLift>H/9;
        auto keys=std::move(buttons);
        plane.assign(p.pixels.size(),bg);
        plane.swap(p.pixels);
        if(layer==Layer::Shade)quickDraw();
        else if(layer==Layer::Open || (login && (!b || !status(b,33))))blankLogin();
        else{page=Home;banner();home();foot();page=LockedScreen;}
        plane.swap(p.pixels);
        buttons=std::move(keys);
    }
    if(layer==Layer::Shade){
        int extent=shadeExtent();
        if(shadeClosing && edge==0)p.flush(extent,H);
        if(extent>edge)p.blit(plane.data()+size_t(edge)*W,edge,extent);
        else if(extent<edge)p.flush(extent,edge);
        edge=extent;
    }else if(layer==Layer::Lock){
        if(layerReady!=(lockLift>H/9)){
            layerReady=!layerReady;
            fill(p.pixels.begin(),p.pixels.end(),bg);
            lockFace(true);
        }
        int lift=clamp(lockLift,0,H);
        p.blit(p.pixels.data()+size_t(lift)*W,0,H-lift);
        p.blit(plane.data(),H-lift,H);
    }else{
        int split=clamp(keyboardTop()-u(5),0,H);
        int up=int(split*unlockProgress),down=int((H-split)*unlockProgress);
        p.blit(plane.data()+size_t(up)*W,0,split-up);
        p.flush(split-up,split+down);
        p.blit(plane.data()+size_t(split)*W,split+down,H);
    }
    return true;
}
void composeMotion(){
    if(jobLocked || backlightOff || page==LockedScreen || (statusOpen&&!shadeClosing))return;
    if(shadePull>0){
        // Keep only the rows covered by the pull-down panel.
        int extent=shadeExtent();
        auto keys=std::move(buttons);
        vector<Color> under(p.pixels.begin()+size_t(W)*extent,p.pixels.end());
        fill(p.pixels.begin(),p.pixels.end(),bg);
        quickDraw();
        copy(under.begin(),under.end(),p.pixels.begin()+size_t(W)*extent);
        p.box(0,extent-u(3),W,u(3),blue);
        buttons=std::move(keys);
    }else if(page==Home && unlockStart!=Clock::time_point{} && !len){
        // A freshly drawn, empty login separates around the dashboard.
        auto dashboard=std::move(p.pixels);
        p.pixels.assign(dashboard.size(),bg);
        blankLogin();
        int split=clamp(keyboardTop()-u(5),0,H);
        int up=int(split*unlockProgress), down=int((H-split)*unlockProgress);
        copy_n(p.pixels.begin()+size_t(up)*W,size_t(split-up)*W,dashboard.begin());
        copy_n(p.pixels.begin()+size_t(split)*W,size_t(H-split-down)*W,
               dashboard.begin()+size_t(split+down)*W);
        p.pixels=std::move(dashboard);
    }
}
int lockLift = 0, returnLift = 0;
Clock::time_point returnStart{}, lockFrame{}, nextPaint{};
bool openingLock=false, liftTouch=false;
void cancelSlide() {
    openingLock=liftTouch=false;
    if (lockLift) dirty = true;
    gesture = -1;
    lockLift = returnLift = 0;
    returnStart = lockFrame = {};
}
void slideTo(int y) {
    if (gesture < 0 || page != LockedScreen || jobLocked || backlightOff) return;
    int lift = clamp(gesture-y, 0, H);
    if (lockLift == lift) return;
    lockLift = lift;
    if (lockFrame == Clock::time_point{}) lockFrame = max(Clock::now(), nextPaint);
}
void slideFrame(Clock::time_point now) {
    if (lockFrame == Clock::time_point{} || now < lockFrame) return;
    nextPaint = now + milliseconds(1000/max(60,int(p.mode.vrefresh)));
    lockFrame = {};
    if (returnLift) {
        auto elapsed = duration_cast<milliseconds>(now-returnStart).count();
        double k = clamp(1.0 - double(elapsed)/(openingLock ? 275. : 155.), 0., 1.);
        if(openingLock){
            if(!k){bool touch=liftTouch;cancelSlide();wake(touch);return;}
            lockLift=H-int((H-returnLift)*k*k);
        }else lockLift = int(returnLift*k*k);
        if (lockLift) lockFrame = nextPaint;
        else cancelSlide();
    }
    dirty = true;
}
void lockFace(bool staticLayer=false) {
    const int offset = jobLocked || staticLayer ? 0 : lockLift;
    if(offset){
        if(login && (!b || !status(b,33))) blankLogin();
        else{
            page=Home;banner();home();foot();page=LockedScreen;buttons.clear();
        }
        // Move the login view and keyboard up together with the finger.
        int visible=clamp(offset,0,H);
        memmove(p.pixels.data()+size_t(H-visible)*W,p.pixels.data(),
                size_t(visible)*W*sizeof(Color));
        p.box(0,0,W,H-visible,bg);
        p.box(0,H-visible,W,u(2),rule);
    }
    int c = W / 2;
    p.picture(8, {c - u(120), H / 15 - offset, u(49), u(49)});
    label({c - u(58), H / 15 - offset, u(180), u(49)}, "Uke Recovery", 24, fg);
    time_t now = time(nullptr);
    tm current{};
    char buffer[96]{};
    if (!b)
        now = 1798054680;
    bool known = now > 1704067200 && localtime_r(&now, &current);
    if (known)
        strftime(buffer, sizeof(buffer), "%H:%M", &current);
    label({left, H * 36 / 100 - offset, W - 2 * left, H / 5}, known ? buffer : "—:—", 160, fg, 1);
    static constexpr const char *months[] = {
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December"};
    static constexpr const char *days[] = {
        "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"};
    string date = "—";
    if (known) {
        string day(t(days[current.tm_wday])), month(t(months[current.tm_mon]));
        auto number = to_string(current.tm_mday);
        if (tr)
            date = number + " " + month + " " + day;
        else if (localeCode()=="en")
            date = day + ", " + month + " " + (current.tm_mday<10 ? "0" : "") + number;
        else if (localeCode().starts_with("zh") || localeCode()=="ja" || localeCode()=="ko")
            date = month + " " + number + (localeCode()=="ko" ? "일 " : "日 ") + day;
        else
            date = day + " " + number + " " + month;
    }
    label({left, H * 56 / 100 - offset, W - 2 * left, H / 16}, date, 29, fg, 1);
    auto battery = powerIndicator();
    auto size = min(u(36), H / 22);
    int cy = H * 66 / 100 - offset;
    drawItem(battery, c - itemWidth(battery, size) / 2, cy, size);
    label({left, cy + size / 2, W - 2 * left, u(24)}, battery.description, 16, muted, 1);
    int markSize = u(32);
    auto task = workIndicator();
    grafit::symbol(p, {c - markSize / 2, H * 32 / 100 - offset - markSize / 2, markSize, markSize}, G::Lock,
                   fg, bg);
    if (jobLocked && task.icon != G::None)
        grafit::symbol(p, {c + markSize, H * 32 / 100 - markSize / 2, markSize, markSize},
                       task.icon, sky(), bg);
    if (jobLocked) {
        uint64_t done = page == Transfer ? doneBytes : downloaded,
                 totalWork = page == Transfer ? allBytes : downloadSize;
        int percent = totalWork ? int(min(1., double(done) / totalWork) * 100) : 0;
        label({left, H * 73 / 100, W - 2 * left, H / 12},
              L("İşlem sürüyor", "Working") +
                  (totalWork ? "  ·  " + to_string(percent) + "%" : string("…")),
              24, mint, 1);
        if (totalWork) {
            p.rounded({W / 4, H * 82 / 100, W / 2, u(8)}, u(4), rule);
            if (percent)
                p.rounded({W / 4, H * 82 / 100, W * percent / 200, u(8)}, u(4), blue);
        }
        label({left, H * 88 / 100, W - 2 * left, H / 15},
              L("Güç tuşu · Ekranı kapat", "Power button · Turn off display"), 19, muted, 1);
        return;
    }
    bool ready = lockLift > H / 9;
    int progress = min(u(122), int(int64_t(lockLift) * u(122) / max(1,H/9+1)));
    label({left, H * 83 / 100 - offset, W - 2 * left, H / 18}, "⌃", 25, ready ? mint : fg, 1);
    label({left, H * 88 / 100 - offset, W - 2 * left, H / 18},
          ready ? L("Açmak için bırak", "Release to unlock") :
                  L("Yukarı kaydırarak aç", "Swipe up to unlock"), 19, ready ? mint : muted, 1);
    Rect handle{c - u(61), H * 95 / 100 - offset, u(122), u(5)};
    p.rounded(handle, u(2), muted);
    if (progress) p.rounded({c-progress/2,handle.y,progress,handle.h},u(2),ready?mint:blue);
}
