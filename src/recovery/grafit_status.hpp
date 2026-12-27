// SPDX-License-Identifier: MIT
// Inside UI. Drawing only consumes snapshots, never requests a credential or a device action.
using G = grafit::Glyph;
grafit::Indicators signals;
vector<string> usbStatus = vector<string>(7, "—");
bool moving = false, pen = false, statusOpen = false;
int statusPage = 0, statusPages = 1;
static constexpr int StatusToggle = 900, StatusPrevious = 901, StatusNext = 902;
struct Indicator {
    G icon;
    string name, description;
    Color color;
    int priority; // Zero keeps inactive devices in the expanded panel only.
    string tag = {};
    G badge = G::None;
    int level = -1;
};
string percentText(int n) const {
    return n < 0 || n > 100 ? "—" : (tr ? "%" : "") + to_string(n) + (tr ? "" : "%");
}
Color amber() const { return light ? 0x915404 : 0xffcb80; }
Color sky() const { return light ? 0x1466aa : 0x95caff; }
Indicator powerIndicator() const {
    int n = b ? health.capacity : percentage;
    auto &state = health.powerState;
    auto &condition = health.powerHealth;
    bool charging = state == "Charging";
    bool absent = health.present == 0 || condition == "No battery";
    bool hot = condition == "Overheat" || condition == "Hot" || condition == "Warm";
    bool cold = condition == "Cold" || condition == "Cool";
    bool fault = !condition.empty() && condition != "Good" && condition != "Unknown";
    bool low = n >= 0 && n <= 20 && !charging;
    bool pc = signals.usbOnline == 1 && usbStatus[0] == "device" && usbStatus[1] == "configured";
    bool turbo = charging && !pc && signals.usbOnline == 1 && usbStatus[4] == "Turbo";
    G badge = absent                    ? G::Cross
              : hot                     ? G::Hot
              : cold                    ? G::Cold
              : fault                   ? (condition == "Over voltage" ? G::Alert : G::Pulse)
              : turbo                   ? G::Turbo
              : charging                ? G::Bolt
              : state == "Full"         ? G::Check
              : state == "Not charging" ? G::Pause
              : low                     ? G::Alert
                                        : G::None;
    Color c = absent                                         ? muted
              : (condition == "Warm" || condition == "Cool") ? amber()
              : fault || (low && n <= 10)                    ? red
              : low || state == "Not charging"               ? amber()
              : charging || state == "Full"                  ? mint
                                                             : fg;
    string desc = absent  ? L("Pil yok", "No battery")
                  : turbo ? L("Turbo şarj", "Turbo charging")
                          : health.charge;
    if (charging && pc && !absent) desc += " · USB";
    if (charging && signals.usbOnline == 1 && usbStatus[5].ends_with(" W")) desc += " · " + usbStatus[5];
    if (!absent && health.batteryHealth != "—")
        desc += " · " + health.batteryHealth;
    if (!absent && health.batteryTemp != "—")
        desc += " · " + health.batteryTemp;
    return {G::Battery, L("Pil", "Battery"),          desc,  c,
            100,        absent ? "" : percentText(n), badge, absent ? -1 : n};
}
Indicator workIndicator() const {
    Indicator job{G::None, L("İşlem", "Task"), L("Beklemede", "Idle"), sky(), 96};
    auto progress = [&](uint64_t done, uint64_t size) {
        if (size) {
            job.level = int(100. * min(done, size) / size);
            job.tag = percentText(job.level);
        }
    };
    if (moving) {
        job.icon = G::Move;
        job.description = L("Taşınıyor", "Moving");
    } else if (page == Transfer) {
        bool verify = phase == "verify";
        job.icon = verify           ? G::Verify
                   : operation == 7 ? G::Backup
                   : operation == 8 ? G::Move
                                    : G::Copy;
        job.description = cancelling       ? L("Durduruluyor", "Stopping")
                          : verify         ? L("Doğrulanıyor", "Verifying")
                          : operation == 7 ? L("USB yedekleme", "USB backup")
                          : operation == 8 ? L("Taşınıyor", "Moving")
                                           : L("Kopyalanıyor", "Copying");
        progress(doneBytes, allBytes);
    } else if (fsState == 2) {
        job.icon = G::Verify;
        job.description = L("Dosya sistemi denetimi", "Filesystem check");
    } else if (netBusy == 5) {
        bool verifying = downloadSize && downloaded == downloadSize;
        job.icon = verifying ? G::Verify : G::Download;
        job.description =
            verifying ? L("İmza denetimi", "Signature check") : L("İndiriliyor", "Downloading");
        progress(downloaded, downloadSize);
    } else if (netBusy >= 10 && netBusy <= 64) {
        if (netBusy == 10) {
            job.icon = G::Verify;
            job.description = L("DNF denetimi", "DNF check");
        } else if (netBusy == 11) {
            job.icon = G::Update;
            job.description = L("DNF güncellemesi", "DNF update");
        } else if (netBusy == 12) {
            job.icon = G::Install;
            job.description = L("Paket kurulumu", "Package installation");
        } else if (netBusy <= 16) {
            job.icon = G::Repair;
            job.description = L("Sistem onarımı", "System repair");
        } else if (netBusy <= 39) {
            job.icon = netBusy == 22 ? G::Verify : G::Install;
            job.description = L("Kurulum hazırlığı", "Setup preparation");
        } else if (netBusy == 40) {
            job.icon = G::Storage;
            job.description = L("Depolama denetimi", "Storage check");
        } else if (netBusy <= 44) {
            job.icon = G::Backup;
            job.description = L("Yedekleme", "Backup");
        } else if (netBusy == 49) {
            job.icon = G::Clean;
            job.description = L("Temizleme", "Cleanup");
        } else if (netBusy >= 50) {
            job.icon = G::Snapshot;
            job.description = L("Anlık görüntü", "Snapshot");
        } else {
            job.icon = G::Archive;
            job.description = L("Arşiv işlemi", "Archive operation");
        }
    } else if (netBusy == 4 || netBusy == 9 || netBusy >= 65) {
        job.icon = G::Update;
        job.description = L("Ağ işlemi", "Network task");
    } else if (page == Sharing && request == 81 && adbState.ends_with('%')) {
        auto n =
            grafit::health_detail::number(string_view(adbState).substr(0, adbState.size() - 1));
        if (n && *n >= 0 && *n <= 100)
            progress(*n, 100);
        job.icon = G::Download;
        job.description = "ADB sideload";
    } else if (page == Confirm && request == Reboot) {
        job.icon = G::Reboot;
        job.description = L("Yeniden başlatma onayı", "Restart confirmation");
    }
    return job;
}
vector<Indicator> statusItems() const {
    auto power = powerIndicator();
    auto job = workIndicator();
    vector<Indicator> items{power};
    const auto &s = signals;
    string unknown = L("Veri yok", "Unavailable"), off = L("Kapalı", "Off"), on = L("Açık", "On"),
           connected = L("Bağlı", "Connected"), detached = L("Bağlı değil", "Disconnected"),
           blocked = L("Engellendi", "Blocked");
    bool transferError = adbState == "failed" || adbState == "!";
    bool usbWarning = (page == Usb || page == Sharing) && (usbError || transferError);
    bool bad = power.color == red || health.cpuHot || health.eol >= 2 ||
               (page == Notice && error) || (netPage(page) && netFailed) || usbWarning;
    if (job.icon != G::None)
        items.push_back(job);
    bool scanning = netBusy == 1 || netBusy == 2, joining = netBusy == 3 || netBusy == 66;
    string wifiDetail = !s.wlan ? unknown : s.wifiBlocked ? blocked : detached;
    G wifiGlyph = s.wlan && !s.wifiBlocked ? G::Wifi : G::WifiOff;
    string gen;
    G wifiMark = G::None;
    Color wifiColor = muted;
    if (s.wifiUp && !s.wifiBlocked) {
        wifiGlyph = s.dbm && s.dbm <= -78   ? G::Signal1
                    : s.dbm && s.dbm <= -65 ? G::Signal2
                                            : G::Wifi;
        if (s.generation)
            gen = to_string(s.generation);
        wifiDetail = s.address ? connected : L("IPv4 yok", "No IPv4");
        if (s.dbm)
            wifiDetail += " · " + to_string(s.dbm) + " dBm";
        for (auto &ap : aps)
            if (ap.size() == 7 && ap[5] == "1") {
                wifiDetail += " · " + freqBand(ap[2]);
                break;
            }
        wifiColor = s.address ? fg : amber();
        if (!s.address)
            wifiMark = G::Alert;
    } else if (!s.wlan)
        gen = "?";
    else if (!s.wifiBlocked)
        wifiMark = G::Cross;
    if (scanning || joining || netBusy == -1) {
        wifiGlyph = G::Search;
        wifiDetail = joining    ? L("Bağlanıyor", "Connecting")
                     : scanning ? L("Taranıyor", "Scanning")
                                : L("Başlatılıyor", "Starting");
        wifiColor = sky();
        wifiMark = G::None;
        gen.clear();
    } else if (wifiFailed && netPage(page)) {
        wifiDetail = L("Bağlantı başarısız", "Connection failed");
        wifiMark = G::Alert;
        wifiColor = red;
    }
    items.push_back({wifiGlyph, "Wi-Fi", wifiDetail, wifiColor,
                     wifiColor == red                  ? 95
                     : s.wifiUp || scanning || joining ? 82
                                                       : 24,
                     gen, wifiMark});
    bool bt = s.pairedLink && !s.btBlocked;
    int level = bt && s.accessory >= 0 ? min(100, ((s.accessory + 5) / 10) * 10) : -1;
    auto btDetail = s.btBlocked ? blocked : !s.bluetooth ? unknown : bt ? connected : detached;
    if (bt)
        btDetail += level < 0 ? L(" · Pil verisi yok", " · No battery data")
                              : L(" · En düşük pil", " · Lowest battery");
    items.push_back({bt            ? G::BtLive
                     : s.btBlocked ? G::BtOff
                                   : G::Bluetooth,
                     "Bluetooth", btDetail,
                     bt ? (level >= 0 && level <= 10 ? amber() : sky()) : muted, bt ? 74 : 14,
                     !s.bluetooth ? "?"
                     : level < 0  ? ""
                                  : percentText(level),
                     G::None, level});
    const auto &role = usbStatus[0], &link = usbStatus[1], &speed = usbStatus[2];
    bool host = role == "host", pc = !host && link == "configured", suspended = link == "suspended";
    bool sharing = page == Sharing || serialLive;
    bool pending = !serialLive && sharing && (request == 80 || request == 81) && adbState.size() == 64;
    string usbDesc = host               ? "OTG"
                     : pc               ? connected
                     : suspended        ? L("Askıda", "Suspended")
                     : s.usbOnline == 1 ? L("Güç bağlı", "Powered")
                     : role == "device" ? L("Aygıt modu", "Device mode")
                     : role == "none" || link == "not attached" || s.usbOnline == 0 ? detached
                                                                                    : unknown;
    string usbTag;
    G usbIcon = host ? G::Host : s.usbOnline == 1 && !pc && !suspended ? G::Plug : G::Usb;
    if (pc && speed != "—") {
        usbDesc += " · " + speed;
        usbTag = speed.starts_with("super-speed") ? "3" : speed == "high-speed" ? "2" : "";
    }
    if (host && usbStatus[6] != "—")
        usbDesc += L(" · Harici disk", " · External disk");
    if (s.usbOnline == 1 && usbStatus[4] != "—")
        usbDesc += " · " + usbStatus[4];
    if (serialLive) {usbTag="TTY"; usbDesc=L("Seri kabuk açık","Serial shell active");} else if (sharing) {
        usbTag = request == Raw                   ? "Disk"
                 : request == 80 || request == 81 ? "ADB"
                 : request == 82                  ? "TTY"
                 : request == 83 || request == 84 ? "M+S"
                                                  : "MTP";
        string mode = request == 81                    ? "Sideload"
                      : request == 82                  ? L("Seri kabuk", "Serial shell")
                      : request == 83 || request == 84 ? "MTP + Serial"
                                                       : usbTag;
        if (request == Mtp || request == 83)
            mode += " · RO";
        if (request == WriteMtp || request == 84)
            mode += " · RW";
        if (pending)
            usbDesc = L("Onay bekliyor", "Approval pending");
        if (adbState == "waiting")
            usbDesc = L("PC bekleniyor", "Waiting for PC");
        if (adbState == "staged")
            usbDesc = L("Aktarıldı", "Staged");
        if (transferError)
            usbDesc = L("Aktarım hatası", "Transfer error");
        usbDesc = mode + " · " + usbDesc;
        usbIcon = request == Raw ? G::Storage : request >= 82 ? G::Serial : G::Usb;
    }
    items.push_back({usbIcon, "USB", usbDesc,
                     transferError           ? red
                     : pending               ? amber()
                     : sharing || pc || host ? sky()
                                             : muted,
                     sharing                                       ? 91
                     : host || pc || suspended || s.usbOnline == 1 ? 65
                                                                   : 0,
                     usbTag,
                     pending     ? G::Lock
                     : suspended ? G::Pause
                                 : G::None});
    items.push_back({G::Pc, "PC",
                     pc            ? L("USB yapılandırıldı", "USB configured")
                     : suspended   ? L("Askıda", "Suspended")
                     : link == "—" ? unknown
                                   : detached,
                     pc ? fg : muted, pc ? 61 : 0});
    bool ssh = remoteInfo.size() == 5;
    bool sshBusy = netBusy >= 6 && netBusy <= 8;
    items.push_back({G::Ssh, "SSH",
                     sshBusy ? L("Durum değişiyor", "Updating")
                     : ssh   ? L("Sunucu etkin", "Server active")
                             : off,
                     ssh ? mint : muted, ssh || sshBusy ? 93 : 0, "",
                     sshBusy ? G::Update : G::None});
    auto device = [&](G icon, string title, bool active) {
        items.push_back(
            {icon, title, active ? connected : detached, active ? fg : muted, active ? 54 : 0});
    };
    device(G::Keyboard, L("Klavye", "Keyboard"), hardwareKeyboard);
    device(G::Mouse, L("Fare", "Mouse"), mouse);
    device(G::Pen, L("Kalem", "Stylus"), pen);
    items.push_back({G::Torch, L("Flaş", "Flashlight"), lights.torch() ? on : off,
                     lights.torch() ? amber() : muted, lights.torch() ? 90 : 0});
    items.push_back({locked ? G::Fixed : G::Rotate, L("Otomatik döndürme", "Auto-rotate"),
                     locked ? off : on, fg, 0});
    bool access = netFd >= 0 || sessionLive || netPage(page) || sharing || page == Terminal || page == Transfer ||
                  page == Manager || page == Backup || page == Details || page == Modes ||
                  page == Target || page == FileConfirm || page == EditName || page == Planner;
    items.push_back({access ? G::Open : G::Lock, L("Oturum", "Session"),
                     sessionLive ? L("Kullanıcı oturumu", "User session")
                     : access    ? L("İşlem oturumu", "Task session")
                                 : L("Korumalı", "Protected"),
                     access ? mint : muted, access ? 68 : 26});
    string cpuDesc = health.cpu;
    if (s.peakMHz > 0)
        cpuDesc += " · " + to_string(s.peakMHz) + " MHz";
    if (s.highClock)
        cpuDesc += L(" · Yüksek", " · High");
    items.push_back({G::Cpu, "CPU", cpuDesc,
                     health.cpuHot ? red
                     : s.highClock ? amber()
                                   : muted,
                     health.cpuHot ? 98
                     : s.highClock ? 77
                                   : 10,
                     "",
                     health.cpuHot ? G::Hot
                     : s.highClock ? G::Up
                                   : G::None});
    auto usage = [&](G icon, string name, string desc, int n) {
        bad |= n >= 90;
        items.push_back({icon, name, n < 0 ? unknown : desc,
                         n >= 90   ? red
                         : n >= 80 ? amber()
                                   : muted,
                         n >= 90   ? 94
                         : n >= 80 ? 76
                                   : 9,
                         n < 0 ? "" : percentText(n), G::None, n});
    };
    usage(G::Memory, L("Bellek", "Memory"), L("Kullanılan bellek", "Memory in use"), s.memory);
    int space = total > 0 && used >= 0 && used <= total ? int(100LL * used / total) : -1;
    usage(G::Storage, L("Depolama", "Storage"),
          to_string(used) + " / " + to_string(total) + " GB · /system", space);
    if (health.eol >= 2)
        items.push_back(
            {G::Storage, "UFS", L("Aşınma uyarısı", "Wear warning"), red, 95, "", G::Alert});
    if (bad)
        items.insert(items.begin() + 1,
                     Indicator{G::Alert, L("Uyarı", "Warning"),
                               (page == Notice && error) ? L("Hata ", "Error ") + to_string(error)
                               : (netPage(page) && netFailed)
                                   ? L("Ağ işlemi başarısız", "Network operation failed")
                               : usbWarning
                                   ? L("USB hatası", "USB error")
                                   : L("Sistem sağlığını kontrol edin", "Check system health"),
                               red, 97});
    return items;
}
// Small qualifiers share the lower corner. Longer percentages and mode names
// stay on the text baseline. Keep identical geometry in both themes.
bool cornerText(const Indicator &i) const {
    return i.tag.size() == 1 && (i.tag == "?" || (i.tag[0] >= '2' && i.tag[0] <= '7'));
}
bool accessoryCell(const Indicator &i) const { return i.icon == G::BtLive && i.level >= 0; }
int symbolWidth(const Indicator &i, int side) const {
    int w = side;
    if (cornerText(i) || accessoryCell(i) || i.badge != G::None)
        w += (side + 4) / 5;
    if (cornerText(i) && i.badge != G::None)
        w += side * 3 / 5;
    return w;
}
int itemWidth(const Indicator &i, int side) const {
    return symbolWidth(i, side) +
           (i.tag.empty() || cornerText(i) ? 0 : side * (int(i.tag.size()) * 43 + 15) / 100);
}
void drawItem(const Indicator &i, int x, int center, int side, bool inPanel = false) {
    const int y = center - side / 2;
    Color paper = inPanel ? cell : bg;
    grafit::symbol(p, {x, y, side, side}, i.icon, i.color, paper, i.level);
    const int d = max(1, side * 3 / 5), gap = max(1, side / 16);
    int bx = x + side + (side + 4) / 5 - d, by = y + side - d + side / 12;
    auto knockout = [&](Rect r) { p.rounded(r.pad(-gap, -gap), max(1, r.w / 3), paper); };
    if (cornerText(i)) {
        // A disconnected/limited link can have both a generation and a warning.
        Rect r{bx + gap, by, d - 2 * gap, d};
        knockout(r);
        p.text(i.tag, r.x, r.y + r.h / 2, d, i.color, r.w, 1, true);
        bx += d;
    }
    if (accessoryCell(i)) {
        int width = max(3, side * 9 / 25), h = max(4, side * 13 / 25);
        Rect pack{bx + d - width, by + d - h, width, h};
        knockout({pack.x, pack.y - gap, pack.w, pack.h + gap});
        p.rounded({pack.x + width / 4, pack.y - gap, max(1, width / 2), gap}, gap / 2, i.color);
        p.rounded(pack, gap, mix(paper, i.color, 85));
        if (i.level > 0) {
            int fill = max(1, (h * clamp(i.level, 0, 100) + 50) / 100);
            p.rounded({pack.x, pack.y + h - fill, width, fill}, gap, i.color);
        }
    }
    if (i.badge != G::None) {
        Rect r{bx, by, d, d};
        knockout(r);
        grafit::symbol(p, r, i.badge, i.color, paper);
    }
    if (!inPanel && !cornerText(i) && !i.tag.empty()) {
        const int offset = symbolWidth(i, side) + side / 10;
        p.text(i.tag, x + offset, center, max(1, side * 2 / 3), i.color,
               itemWidth(i, side) - offset);
    }
}
void banner() {
    int y = bar / 2, logo = min(u(42), bar * 58 / 100), side = min(u(26), bar * 39 / 100);
    if(page==Manager){
        p.icon(left+logo/2+int(u(52)*(1.-titleProgress)),y,logo/3,8,mix(bg,blue,int(255*titleProgress)));
        hit({left,0,logo+u(9),bar},Back);
    }else p.picture(8, {left, y - logo / 2, logo, logo});
    int start = left + logo + u(10), end = W - left, gap = max(2, side * 2 / 5);
    auto items = statusItems();
    bool capture=canCapture();
    if(adbLive){
        end-=u(70);
        chip({end,u(5),u(68),bar-u(10)},ShowAdb,"ADB",true);
    }
    int controls = u(98)+(capture?u(48):0);
    bool display = !vertical && W >= u(1040) && (page == Home || page == Settings);
    if (display)
        controls += u(98);
    int title = W >= u(1080) ? u(206) : W >= u(800) ? u(160) : page==Manager ? u(120) : 0;
    int limit = start + title + controls;
    vector<Indicator> shown;
    for (auto &i : items)
        if (i.priority > 0)
            shown.push_back(i);
    stable_sort(shown.begin(), shown.end(),
                [](const auto &a, const auto &b) { return a.priority > b.priority; });
    int count = 0, room = end - limit - side - gap;
    for (auto &i : shown)
        room -= itemWidth(i, side) + gap;
    while (room < (count ? side * 3 / 2 : 0) && shown.size() > 1) {
        room += itemWidth(shown.back(), side) + gap;
        shown.pop_back();
        ++count;
    }
    for (auto &i : shown) {
        end -= itemWidth(i, side);
        drawItem(i, end, y, side);
        end -= gap;
    }
    if (count) {
        end -= side * 3 / 2;
        label({end, 0, side * 3 / 2, bar}, "+" + to_string(count), 16, muted, 1);
    }
    end -= side + gap;
    grafit::symbol(p, {end, y - side / 2, side, side}, G::Down, muted, bg);
    hit({end, 0, W - left - end, bar}, StatusToggle);
    if(capture){
        end-=u(48);
        Rect camera{end+(u(48)-side)/2,y-side/3,side,side*2/3};
        p.rounded(camera,u(3),fg);
        p.rounded(camera.pad(u(2),u(2)),u(2),bg);
        p.rounded({camera.x+side/4,camera.y-u(3),side/2,u(4)},u(2),fg);
        p.disc(camera,camera.x+side/2,y,side/5,fg,true);
        hit({end,0,u(48),bar},3170);
    }
    if (display) {
        end -= u(98);
        grafit::symbol(p, {end + gap, y - side / 2, side, side}, G::Sun, muted, bg);
        label({end + gap + side, 0, u(98) - side - gap, bar}, percentText(health.brightness), 16,
              fg, 1);
        hit({end, 0, u(98), bar}, DisplaySettings);
    }
    end -= u(48);
    grafit::symbol(p, {end + (u(48) - side) / 2, y - side / 2, side, side},
                   locked ? G::Fixed : G::Rotate, locked ? sky() : muted, bg);
    hit({end, 0, u(48), bar}, Lock);
    end -= u(50);
    string code(localeCode().substr(0,localeCode().find_first_of("_@")));
    for (auto &ch : code) ch = char(ch - 'a' + 'A');
    label({end, 0, u(50), bar}, code, 17, fg, 1);
    hit({end, 0, u(50), bar}, Language);
    if(page==Manager){
        int shift=int(u(52)*(1.-titleProgress));
        int room=max(0,end-start-u(6));
        if(shift && room>u(165))
            label({start+int((room-u(148))*titleProgress),0,u(148),bar},"Uke Recovery",18,
                  mix(fg,bg,int(255*titleProgress)));
        label({start+shift,0,max(0,room-shift),bar},L("Dosyalar","Files"),23,
              mix(bg,fg,int(255*titleProgress)));
    }else if (end - start >= u(159))
        label({start, 0, end - start - u(4), bar}, "Uke Recovery", end - start >= u(201) ? 26 : 21,
              fg,rightToLeft()?2:0);
    p.box(left, bar - 1, W - 2 * left, 1, rule);
}
bool canCapture() const {
    return !toolBusy()&&!backlightOff&&!jobLocked&&
        (page==Home||page==Health||page==Monitor||page==SectionMenu||
         (page==Manager&&overlay==Overlay::None)||(page==Settings&&settingsTab==0));
}
Clock::time_point toastUntil{};
string toastText;
void toast(string text){
    toastText=std::move(text);
    toastUntil=Clock::now()+milliseconds(2100);
    dirty=true;
}
void saveScreen(){
    if(!canCapture())return;
    statusOpen=quickOpen=false;
    toastUntil={};focus=false;
    draw();
    bool saved=b&&recovery_capture&&p.pixels.size()==size_t(W)*H&&
        recovery_capture(b,p.pixels.data(),W,H);
    toast(saved?L("Ekran görüntüsü ev klasörüne kaydedildi.","Screenshot saved in your home folder."):
          L("Kaydedilemedi. Oturumu ve pili denetleyin.","Could not save. Check your session and battery."));
}
void statusDraw() {
    auto items = statusItems();
    // Put the current task and urgent warnings on the first page.
    stable_partition(items.begin(), items.end(), [](const auto &i) { return i.priority >= 90; });
    int wide = W - 2 * left;
    int arrow = min(u(30), bar / 2);
    grafit::symbol(p, {left, bar / 2 - arrow / 2, arrow, arrow}, G::Down, muted, bg);
    label({left + u(44), 0, wide - u(44), bar}, L("Cihaz durumu", "Device status"), 26, fg);
    hit({left, 0, wide, bar}, Back);
    Rect grid{left, bar, wide, bottom - bar - u(6)};
    int cols = clamp(grid.w / u(402), 1, 3);
    int rows = clamp(grid.h / u(96), 1, 9);
    int capacity = rows * cols;
    statusPages = (int(items.size()) + capacity - 1) / capacity;
    statusPage = clamp(statusPage, 0, statusPages - 1);
    for (int j = 0; j < capacity; ++j) {
        int index = statusPage * capacity + j;
        if (index >= int(items.size()))
            break;
        auto &i = items[index];
        auto r = grid.cell(j % cols, j / cols, cols, rows, u(10));
        panel(r, cell);
        int side = min(u(32), r.h / 2);
        int offset = u(16) + side * 2;
        drawItem(i, r.x + u(14), r.y + r.h / 2, side, true);
        Rect body{r.x + offset, r.y + u(7), r.w - offset - u(14), r.h - u(18)};
        Rect title = body.cell(0, 0, 1, 2);
        label(title, i.tag.empty() || cornerText(i) ? i.name : i.name + "  " + i.tag, 20, i.color);
        label(body.cell(0, 1, 1, 2), i.description, 16, muted);
        if (i.level >= 0) {
            int h = u(4), w = body.w * min(i.level, 100) / 100;
            int y = r.y + r.h - u(10);
            p.rounded({body.x, y, body.w, h}, h / 2, rule);
            if (w)
                p.rounded({body.x, y, w, h}, min(h, w) / 2, i.color);
        }
    }
    Rect nav{left, bottom, wide, H - bottom};
    auto key = [&](int col, int id, string title) {
        chip(nav.cell(col, 0, canCapture()?4:3, 1, u(10)).pad(0, nav.h / 7), id, title);
    };
    if(canCapture())key(3,3170,L("Ekranı kaydet","Screenshot"));
    key(0, statusPage ? StatusPrevious : 0, L("Önceki", "Previous"));
    key(1, Back,
        L("Kapat", "Close") + "   " + to_string(statusPage + 1) + " / " + to_string(statusPages));
    key(2, statusPage + 1 < statusPages ? StatusNext : 0, L("Sonraki", "Next"));
}
void statusPress(int id) {
    if(shadeStart>=0)resetShade();
    if(quickOpen && quickPress(id))return;
    if (id == StatusNext)
        statusPage = min(statusPage + 1, statusPages - 1);
    else if (id == StatusPrevious)
        statusPage = max(statusPage - 1, 0);
    else if (id == Back || id == StatusToggle) {
        statusOpen = !statusOpen;
        quickOpen=false;
        statusPage = selection = 0;
        repeat = reveal = {};
        physicalAlt = physicalShift = ctrl = focus = false;
    }
    buttons.clear();
    dirty = true;
}

// Local-only shade. No activity history or notification text is retained.
static constexpr int QuickDetails=3600,QuickLight=3601,QuickTorch=3602,
    QuickRotate=3603,QuickLevel=3604,QuickRate=3610;
bool quickOpen=false;
int shadeStart=-1, shadeX=0, shadePull=0, shadeButton=-1;
bool shadeClosing=false, shadeMoved=false;
int shadeExtent() const {return clamp(shadeClosing?H-shadePull:shadePull,0,H);}
Clock::time_point entered{}, animationFrame{}, unlockStart{};
double titleProgress=1., unlockProgress=1.;
void resetShade(){
    if(layer==Layer::Shade)dropLayer();
    shadeStart=shadeButton=-1;shadePull=0;shadeClosing=shadeMoved=false;
}
void slideShade(int y,int x=-1) {
    if(shadeStart<0)return;
    int dy=y-shadeStart,dx=x<0?0:x-shadeX;
    if(!shadeMoved && max(abs(dx),abs(dy))>u(5)){
        shadeMoved=true;
        if(shadeClosing && shadeButton==QuickLevel && abs(dx)>abs(dy)){
            resetShade();dragControl=QuickLevel;moveControl(x,false);return;
        }
    }
    int delta=clamp(shadeClosing?-dy:dy,0,H);
    if(delta!=shadePull && (shadeMoved||shadePull)){shadePull=delta;dirty=true;}
}
void finishShade(int x,int y) {
    slideShade(y,x);
    if(dragControl==QuickLevel){moveControl(x,true);return;}
    int tapY=shadeStart;
    bool show=shadePull>=min(H/7,u(96)), tapOnly=!shadeMoved;
    bool close=shadeClosing;
    int target=shadeButton;
    resetShade();dirty=true;
    if(close){
        if(!quickOpen || !statusOpen)return;
        if(show){statusPress(Back);return;}
        if(tapOnly && target>0){
            touchPress=touched=true;
            if(b)action(b,50,nullptr,nullptr);
            if(target==QuickLevel){dragControl=QuickLevel;moveControl(x,true);}
            else press(target);
            touchPress=false;
        }
        return;
    }
    if(show){
        statusOpen=quickOpen=true;
        selection=0;focus=false;repeat=reveal={};
        buttons.clear();
    }else if(tapOnly){
        for(auto btn:buttons)if(btn.hit(shadeX,tapY)){
            touchPress=true;press(btn.id,btn.put);touchPress=false;break;
        }
    }
}
void quickDraw(){
    Rect safe{left,0,W-2*left,H};
    int gap=u(9), top=bar, h=min(u(68),H/10);
    auto row=[&](){Rect r{left,top,safe.w,h};top+=h+gap;return r;};
    label({left,0,safe.w*2/3,bar},L("Hızlı ayarlar","Quick settings"),28,fg);
    chip({W-left-safe.w/3,bar/7,safe.w/3,bar*5/7},QuickDetails,L("Cihaz durumu","Device status"));
    Rect toggles=row();
    auto toggle=[&](int i,int id,string text,bool on){
        chip(toggles.cell(i,0,4,1,gap),id,text,on);
    };
    toggle(0,QuickLight,L("Oto ışık","Auto light"),followLight);
    toggle(1,QuickRotate,L("Oto yön","Auto rotate"),!locked);
    toggle(2,QuickTorch,L("Fener","Torch"),lights.torch());
    toggle(3,canCapture()?3170:0,L("Görüntü al","Screenshot"),false);
    Rect level=row();
    panel(level,cell);
    int n=clamp(health.brightness,0,100);
    auto rail=level.pad(u(16),max(1,level.h/2-u(4)));
    rail.w=rail.w*3/4;
    p.rounded(rail,u(4),rule);
    int pos=rail.w*n/100;
    p.rounded({rail.x,rail.y,pos,rail.h},u(4),blue);
    p.rounded({rail.x+pos-u(9),level.y+level.h/2-u(9),u(18),u(18)},u(9),blue);
    hit({rail.x,level.y,rail.w,level.h},QuickLevel);
    label({rail.x+rail.w,level.y,level.x+level.w-rail.x-rail.w,level.h},percentText(health.brightness),21,fg,1);
    Rect hz=row();
    for(int i=0;i<4;++i){
        auto r=hz.cell(i,0,4,1,gap);
        int value=Panel::rates[i];
        bool enabled=p.panelModes[i].vrefresh!=0;
        if(enabled)chip(r,QuickRate+i,to_string(value)+" Hz",int(p.mode.vrefresh)==value);
        else label(r,to_string(value)+" Hz",18,muted,1);
    }
    label(row(),L("Devam eden işlemler","Running tasks"),23,fg);
    vector<pair<string,string>> jobs;
    auto work=workIndicator();
    if(work.icon!=G::None)jobs.emplace_back(work.description,work.tag);
    if(fileQueue||serviceFiles)jobs.emplace_back(L("Dosya aktarımı","File transfer"),
        paused?L("Duraklatıldı","Paused"):quantity(doneBytes)+" / "+quantity(allBytes));
    if(serialLive)jobs.emplace_back(L("Seri kabuk","Serial shell"),"USB ACM");
    if(ramLive)jobs.emplace_back(L("Rust kabuğu","Rust shell"),"RAM");
    if(adbLive)jobs.emplace_back("ADB",L("Etkin","Active"));
    if(netFd>=0)jobs.emplace_back(offlineFiles?L("Dosya hizmeti","File service"):"Wi-Fi",
        netBusy?taskName():L("Etkin","Active"));
    if(!remoteInfo.empty())jobs.emplace_back("SSH",L("Etkin","Active"));
    if(fsState==2)jobs.emplace_back(L("Dosya sistemi","File system"),L("Denetleniyor","Checking"));
    if(checkingFirmware())jobs.emplace_back(L("Üretici yazılımı","Firmware"),L("Denetleniyor","Checking"));
    if(jobs.empty())jobs.emplace_back(L("Devam eden işlem yok","No running tasks"),"");
    int count=int(jobs.size());
    int cols=count>4 && !vertical?2:1;
    int lines=(count+cols-1)/cols;
    Rect area{left,top,safe.w,min(bottom-top-gap,lines*(h+gap))};
    for(int i=0;i<count && area.h>0;++i){
        auto r=area.cell(i%cols,i/cols,cols,lines,gap);
        panel(r,cell);
        rowInfo(r.pad(u(12),0),jobs[i].first,jobs[i].second);
    }
    chip({left,bottom+gap/2,safe.w,H-bottom-gap},Back,L("Kapat","Close"));
}
bool quickPress(int id){
    if(id==Back||id==StatusToggle)return false;
    dirty=true;
    if(id==QuickDetails){quickOpen=false;statusPage=0;return true;}
    if(!touchPress)return true;
    if(id==QuickLight)autoBrightness(!followLight);
    if(id==QuickRotate){
        locked=!locked;pendingRotation=-1;
        if(b)action(b,51,nullptr,nullptr);
    }
    if(id==QuickTorch&&!lights.torch(!lights.torch(),false))
        toast(L("Fener kullanılamıyor.","Torch unavailable."));
    if(id>=QuickRate&&id<QuickRate+4&&!p.setRate(Panel::rates[id-QuickRate]))
        toast(L("Bu ekran modu açılamadı.","Display mode unavailable."));
    return true;
}
