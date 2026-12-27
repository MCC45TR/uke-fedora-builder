// SPDX-License-Identifier: MIT
// Persistent preferences contain no session handles or credentials.
static constexpr const char *prefPath = "/system/var/lib/uke-recovery/grafit.conf";
static constexpr array<int,6> timeouts={0,15,30,60,120,300};
static bool validTimeout(int t){return find(timeouts.begin(),timeouts.end(),t)!=timeouts.end();}
// The preference survives a blanked panel, an SSC restart or late enumeration.
// Only run a stream after local sign-in has started the sensor supervisor.
bool followLight = false;
Clock::time_point lightCheck{};
void checkLight(Clock::time_point now) {
    if (!followLight || !b || backlightOff || jobLocked || page == LockedScreen ||
        !status(b,32)) {
        if (lights.automatic()) lights.automatic(false,false);
        lightCheck = {};
        return;
    }
    if (now < lightCheck) return;
    if (lights.upgradeAvailable()) lights.automatic(false,false);
    if (!lights.automatic() && lights.automatic(true,false)) dirty = true;
    lightCheck = now + seconds(lights.automatic() ? 15 : 3);
}
void autoBrightness(bool enable) {
    followLight = enable;
    manualBrightness = -1;
    lightCheck = {};
    checkLight(Clock::now());
    dirty = true;
}
bool brightness(int percent) {
    if(percent<5||percent>100||backlightOff)return false;
    lights.automatic(false,false);
    if(b&&!grafit::setBrightness(percent))return false;
    followLight=false;
    manualBrightness=health.brightness=percent;
    dirty=true;
    return true;
}
// v1/v2 are read only for migration. Never remount the Fedora root to save UI state.
bool preferenceError=false;
RecoveryPrefs previousPrefs{};
void preferences(bool save) {
    if(!b || getpid()!=1 || !recovery_preferences) return;
    RecoveryPrefs pref{};
    if(save){
        if(page!=Settings)return;
        pref={{scale,light,idle,privateIdle,login,hidden,int(readOnly)|(adbAfterLogin?2:0),tr,turkish,locked,recordMask,
               screenSeconds,manualBrightness,locked?(pendingRotation>=0?pendingRotation:p.rot):0,
               accentChoice,followLight},{}};
        auto locale=localeCode();
        if(locale.size()>=sizeof(pref.language)){preferenceError=true;return;}
        memcpy(pref.language,locale.data(),locale.size());
        if(!memcmp(&pref,&previousPrefs,sizeof(pref)))return;
        preferenceError=recovery_preferences(b,&pref,true)!=0;
        if(!preferenceError) previousPrefs=pref;
        return;
    }
    int result=recovery_preferences(b,&pref,false);
    if(result==0){
        auto v=pref.value;
        scale=v[0];light=v[1];idle=v[2];privateIdle=v[3];login=v[4];hidden=v[5];
        readOnly=v[6]&1;adbAfterLogin=v[6]&2;tr=v[7];turkish=v[8];locked=v[9];recordMask=v[10];screenSeconds=v[11];
        followLight=v[15] && v[12]==-1;
        if(v[12]>=5&&grafit::setBrightness(v[12]))manualBrightness=v[12];
        if(locked)pendingRotation=v[13];
        accentChoice=v[14];
        setLocale(pref.language);
        previousPrefs=pref;return;
    }
    preferenceError=result<0;
    for (auto path : {"/system/var", "/system/var/lib", "/system/var/lib/uke-recovery"}) {
        struct stat dir{};
        if (lstat(path, &dir) || !S_ISDIR(dir.st_mode) || dir.st_uid != 0 || (dir.st_mode & 0022))
            return;
    }
    int fd = open(prefPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0)
        return;
    struct stat st{};
    char data[129]{};
    bool safe = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == 0 &&
                !(st.st_mode & 0077) && st.st_size > 0 && st.st_size < 128 &&
                read(fd, data, 128) == st.st_size;
    close(fd);
    int z, d, a, k, l, h, m, tv, kv, o, mask;
    int version, timeout=60, bright=-1, rot=0;
    if(!safe)return;
    int n=sscanf(data,"%d %d %d %d %d %d %d %d %d %d %d %d %d %d %d",
        &version,&z,&d,&a,&k,&l,&h,&m,&tv,&kv,&o,&mask,&timeout,&bright,&rot);
    if(!((n==12 && version==1)||(n==15 && version==2)) ||
       (l!=0&&l!=1) || !validTimeout(timeout) || rot<0 || rot>3 ||
       (bright!=-1 && (bright<5 || bright>100)))return;
    if (z < 6 || z > 12 || !(a == 0 || a == 30 || a == 60 || a == 120 || a == 300) ||
        !(k == 60 || k == 90 || k == 180) || mask < 0 || mask > 15)
        return;
    scale = z;
    light = d;
    idle = a;
    privateIdle = k;
    // v1 stored the old opt-in default even when the user had never changed it.
    login = version==1 || l;
    screenSeconds=timeout;
    if(bright>=5 && grafit::setBrightness(bright))manualBrightness=bright;
    if(o && version==2)pendingRotation=rot;
    hidden = h;
    readOnly = m;
    tr = tv;
    turkish = kv;
    locked = o;
    recordMask = mask;
}
void refreshHealth() {
    if (b) {
        auto sample = grafit::health(false, slot, healthLanguage(),status(b,29)==1);
        // A private network session owns /system. Keep the last verified
        // installation data while the UI cannot see the mounted OS.
        if(netFd>=0 && sample.installDate=="—"){
            sample.installAge=health.installAge;
            sample.installDate=health.installDate;
            sample.os=health.os;
        }
        if(netFd>=0 && sample.latestDev=="—")sample.latestDev=health.latestDev;
        if(netFd>=0 && sample.latestStable=="—")sample.latestStable=health.latestStable;
        auto sensors = grafit::indicators::sample();
        auto ports = usbLines(0);
        if (ports.size() != 7)
            ports.assign(7, "—");
        bool change =
            sensors != signals || ports != usbStatus || sample.powerState != health.powerState ||
            sample.powerPhase != health.powerPhase || sample.powerHealth != health.powerHealth ||
            sample.capacity != health.capacity || sample.present != health.present ||
            sample.cpuHot != health.cpuHot || sample.uptime != health.uptime ||
            sample.cpu != health.cpu || sample.gpu != health.gpu ||
            sample.charge != health.charge || sample.batteryTemp != health.batteryTemp ||
            sample.installAge!=health.installAge || sample.brightness != health.brightness;
        if (page == Settings && settingsTab == 5) {
            sample.slotA = health.slotA;
            sample.slotB = health.slotB;
        }
        signals = sensors;
        usbStatus = std::move(ports);
        health = std::move(sample);
        dirty |= change;
    } else {
        health.cpu = "41 °C";
        health.gpu = "38 °C";
        health.kernel = "7.4.0-dev";
        health.channel = "Dev";
        health.os = "Fedora Rawhide";
        health.installAge = L("32 gün", "32 days");
        health.installDate = "21.11.2026";
        health.powerState = "Charging";
        health.powerHealth = "Good";
        signals.usbOnline = 1;
        usbStatus[4] = "Turbo";
        health.charge = L("Turbo şarj", "Turbo charge");
        health.brightness = 62;
        health.latestDev = health.kernel;
        health.latestStable = "7.3.10-senemos";
        health.slotA = health.kernel;
        health.slotB = "7.3.10-senemos";
        health.batteryTemp = "31 °C";
        health.batteryHealth = L("İyi", "Good");
        health.uptime = "12 min";
    }
}
string lastKernel() const {
    return health.channel == "Dev"      ? health.latestDev
           : health.channel == "Stable" ? health.latestStable
                                        : "—";
}
void toggle(Rect r, int id, string_view title, bool on) {
    int w = min(u(59), r.w / 4), h = min(w / 2, r.h * 65 / 100);
    label({r.x, r.y, r.w - w - u(12), r.h}, title, 19, id ? fg : muted);
    Rect sw{r.x + r.w - w, r.y + (r.h - h) / 2, w, h};
    p.rounded(sw, h / 2, on ? blue : rule);
    int m = max(1, h / 8);
    p.rounded({sw.x + m + (on ? w - h : 0), sw.y + m, h - 2 * m, h - 2 * m}, h / 2,
              on ? ink : muted);
    hit(r, id);
}
void choices(Rect r, int first, const vector<string> &labels, int chosen) {
    for (size_t i = 0; i < labels.size(); ++i)
        chip(r.cell(i, 0, labels.size(), 1, u(7)), first + i, labels[i], int(i) == chosen);
}
string settingsName(int i) const {
    const char *trNames[] = {"Ekran ve CPU",         "Güvenlik", "Gizlilik",  "Dil ve giriş",
                             "USB aygıtları", "Açılış ve yuvalar", "Günlükler", "Hakkında"};
    const char *enNames[] = {"Display and CPU",     "Lock and session", "Privacy", "Language and input",
                             "USB devices", "System slots",     "Logs",    "About"};
    return L(trNames[i], enNames[i]);
}
int settingsTab = 0;
static constexpr int perPage = 12;
static constexpr int languagePages = (size(i18n::locales) + perPage - 1) / perPage;
int languagePage = 0;
bool languageOpen = false;
void languageGrid(Rect area) {
    int gap = u(7);
    int cols = vertical ? 2 : 3;
    int rows = perPage/cols;
    Rect nav = area.cell(0, rows, 1, rows+1, gap);
    for (int n=0; n<perPage; ++n) {
        int index = languagePage*perPage + n;
        if (index >= int(size(i18n::locales))) break;
        auto &l = i18n::locales[index];
        auto cell = area.cell(n%cols,n/cols,cols,rows+1,gap);
        chip(cell, LangFirst+n, string(l.lookup("Language name")), l.code == localeCode());
    }
    chip(nav.cell(0,0,3,1,gap), LangFirst+perPage, "←");
    label(nav.cell(1,0,3,1,gap), to_string(languagePage+1)+" / "+to_string(languagePages),18,fg,1);
    chip(nav.cell(2,0,3,1,gap), LangFirst+perPage+1, "→");
}
bool languagePress(int id) {
    int n = id-LangFirst;
    if (n<0 || n>perPage+1) return false;
    if (n>=perPage)
        languagePage = (languagePage + (n==perPage ? -1 : 1) + languagePages)%languagePages;
    else {
        int index = languagePage*perPage+n;
        if (index >= int(size(i18n::locales))) return true;
        setLocale(i18n::locales[index].code);
        languageOpen = false;
        refreshHealth();
        if (page == Settings) preferences(true);
    }
    dirty = true;
    return true;
}
void settings() {
    heading(preferenceError?L("Ayarlar · Kaydedilemedi","Settings · Could not save"):L("Ayarlar", "Settings"));
    Rect a = content(), side = a;
    int gap = u(14);
    if (vertical) {
        side.h = a.h * 26 / 100;
        a.y += side.h + gap;
        a.h -= side.h + gap;
    } else {
        side.w = a.w * 29 / 100;
        a.x += side.w + gap;
        a.w -= side.w + gap;
        side.h = min(side.h, u(485));
    }
    int columns = vertical ? 2 : 1;
    int icons[] = {14, 5, 5, 6, 11, 12, 7, 3};
    for (int i = 0; i < 8; i++) {
        auto r = side.cell(i % columns, i / columns, columns, 8 / columns, u(6));
        bool selected = i == settingsTab;
        if (selected) {
            panel(r, blue);
            panel(r.pad(u(2), u(2)), mix(cell, blue, 30));
        }
        int w = min(r.w / 5, u(58));
        p.icon(r.x + w / 2, r.y + r.h / 2, min(w / 5, r.h / 4), icons[i], selected ? blue : muted);
        label({r.x + w, r.y, r.w - w - u(6), r.h}, settingsName(i), 18, selected ? blue : fg);
        hit(r, SettingsFirst + i);
    }
    int size = min(u(61), a.h / 8);
    auto band = [&](int pos, int count = 1) {
        return Rect{a.x, a.y + a.h * pos / 100, a.w, a.h * count / 100};
    };
    auto line = [&](int pos) {
        Rect r = band(pos);
        r.h = size;
        return r.pad(u(18), 0);
    };
    if (settingsTab == 0) {
        panel(band(0, 27), cell);
        label(line(2).cell(0,0,2,1), L("Arayüz ölçeği", "Interface scale"), 21, fg);
        chip(line(2).cell(1,0,2,1),3101,L("Vurgu","Accent")+" · "+(accentChoice?to_string(accentChoice):L("Oto","Auto")),true);
        choices(line(14), ScaleFirst, {"1.5×", "1.75×", "2×", "2.25×", "2.5×", "2.75×", "3×"},
                scale - 6);
        panel(band(30, 56), cell);
        auto r = line(30);
        rowInfo(r, L("Ekran parlaklığı", "Brightness"),
                health.brightness < 0 ? "—" : to_string(health.brightness) + "%");
        auto track = line(40);
        track.h = max(u(31), size * 2 / 3);
        int y = track.y + track.h / 2;
        p.rounded({track.x, y, track.w, u(7)}, u(3), rule);
        if (health.brightness >= 0) {
            int x = track.w * clamp(health.brightness, 0, 100) / 100;
            p.rounded({track.x, y, x, u(7)}, u(3), blue);
            p.rounded({track.x + x - u(10), y - u(7), u(20), u(20)}, u(10), blue);
            hit(track, Brightness);
        }
        toggle(line(49), ToggleAuto, followLight && !lights.automatic()
               ? L("Parlaklık · sensör bekleniyor", "Brightness · waiting for sensor")
               : L("Otomatik parlaklık", "Automatic brightness"), followLight);
        toggle(line(60), ToggleTorch, L("El feneri · 60 sn", "Flashlight · 60 s"), lights.torch());
        auto rotation=line(71);
        label(rotation.cell(0,0,3,1,u(5)),L("Döndürme","Rotation"),18,fg);
        rotation.x+=rotation.w/3;rotation.w=rotation.w*2/3;
        choices(rotation,1050,{L("Oto","Auto"),"0°","90°","180°","270°"},locked?p.rot+1:0);
        Rect bottom = line(87);
        choices(bottom.cell(0, 0, 2, 1, u(10)), ThemeFirst, {L("Koyu", "Dark"), L("Açık", "Light")}, light);
        choices(bottom.cell(1, 0, 2, 1, u(10)), CpuFirst,
                {L("CPU otomatik", "CPU auto"), L("CPU tasarruf", "CPU saver")}, b ? status(b, 16) : 0);
    } else if (settingsTab == 1) {
        panel(band(0, 27), cell);
        label(line(2), L("Ana ekranda boşta kalınca kilitle", "Lock when idle at home"), 21, fg);
        choices(line(14), TimeoutFirst, {L("Kapalı", "Off"), "30 s", "1 min", "2 min", "5 min"},
                idle == 0     ? 0
                : idle == 30  ? 1
                : idle == 60  ? 2
                : idle == 120 ? 3
                              : 4);
        panel(band(32, 43), cell);
        toggle(line(34), (guest() || (netFd>=0 && (!b || !status(b,23)))) ? 0 : LoginToggle,
               L("Açılışta kullanıcı parolası sor", "Authenticate at startup"), login);
        label(line(46), L("Hassas ekranları kilitle", "Lock private screens"), 18, muted);
        choices(line(59), PrivacyFirst, {"60 s", "90 s", "180 s"},
                privateIdle == 60   ? 0
                : privateIdle == 90 ? 1
                                    : 2);
        label(line(72),L("Ekranı kapat", "Screen off"),18,fg);
        auto row=line(84);
        row.w=row.w*3/4;
        choices(row,1060,{L("Yok","Off"),"15s","30s","1m","2m","5m"},
                int(find(timeouts.begin(),timeouts.end(),screenSeconds)-timeouts.begin()));
        auto lock=line(84);lock.x+=row.w+u(6);lock.w-=row.w+u(6);
        chip(lock, ScreenLock, L("Kilitle", "Lock"), true);
    } else if (settingsTab == 2) {
        panel(band(0, 60), cell);
        toggle(line(3), HiddenToggle, L("Gizli dosyaları sakla", "Hide hidden files"), hidden);
        toggle(line(16), ReadToggle, L("MTP’yi salt okunur aç", "Open MTP read-only"), readOnly);
        toggle(line(29),AdbAfterLogin,L("İlk girişten sonra ADB’yi açık tut","Keep ADB on after first sign-in"),adbAfterLogin);
        rowInfo(line(43), L("Doğrulama", "Authentication"),
                login ? L("Oturum başına", "Session") : L("İşlem başına", "Per action"));
        card(band(66, 22), SettingsFirst + 1, settingsName(1),
             L("Kilitlenince yetkiler kapanır.", "Locking ends authorization."),
             artwork::sessionLock);
    } else if (settingsTab == 3) {
        label(line(0), L("Dil", "Language"), 21, fg);
        languageGrid(band(13,55));
        label(line(69), L("Klavye düzeni", "Keyboard layout"), 21, fg);
        choices(line(82), KbFirst, {"Türkçe Q", "English US"}, !turkish);
    } else if (settingsTab == 4) {
        panel(band(0, 50), cell);
        rowInfo(line(3), L("Fare", "Mouse"), mouse ? L("Bağlı", "Connected") : "—");
        rowInfo(line(17), L("Fiziksel klavye", "Physical keyboard"),
                hardwareKeyboard ? L("Bağlı", "Connected") : "—");
        rowInfo(line(31), L("Ekran klavyesi", "On-screen keyboard"),
                hardwareKeyboard ? L("Gizli", "Hidden") : L("Etkin", "Enabled"));
        card(band(57, 24), Shell, "Terminal",
             L("USB aygıtları otomatik algılanır.", "USB input is detected automatically."), 5);
    } else if (settingsTab == 5) {
        int active = runningSlot ? runningSlot : slot;
        for (int i = 0; i < 2; i++) {
            string version = i ? health.slotB : health.slotA;
            auto r = band(i * 26, 23);
            string name = L("Yuva ", "Slot ") + (i ? "B" : "A") +
                          (active == i + 1 ? L(" · Etkin", " · Active") : "");
            card(r,
                 active == i + 1 ? 0
                 : !slotReady    ? SlotRefused
                 : i             ? B
                                 : A,
                 name, version, i ? artwork::slotB : artwork::slotA, active == i + 1);
        }
        card(band(54, 22), KernelInfo, L("Çekirdek ve kanal", "Kernel and channel"), versionText(),
             artwork::kernel);
        if (slotReady)
            chip(line(82), Rescue, L("Kurtarma sistemini başlat", "Boot rescue"));
        else
            label(line(82),
                  nextSlot && nextSlot != active
                      ? L("Sonraki açılış · ", "Next boot · ") + (nextSlot == 1 ? "A" : "B")
                  : slotReady
                      ? L("Diğer yuvayı seçip doğrulayın.", "Select the other slot to verify it.")
                      : L("Yuva değişimi şu anda kilitli.", "Slot change currently locked."),
                  17, muted);
    } else if (settingsTab == 6) {
        panel(band(0, 61), cell);
        for (int i = 0; i < 4; i++)
            toggle(line(2 + i * 14), LogFirst + i, logTitle(i), recordMask & (1 << i));
        chip(line(66), OpenLog, L("Günlüğü görüntüle", "View logs"));
        chip(line(81), OpenExport, L("USB’ye aktar", "Export to USB"), true);
    } else {
        panel(band(0, 84), cell);
        auto r = line(3);
        p.picture(8, {r.x, r.y, r.h, r.h});
        r.x += r.h + u(12);
        r.w -= r.h + u(12);
        label(r, "Uke Recovery    3.22.0", 23, fg);
        hit(line(3), AboutIcon);
        rowInfo(line(16), L("Cihaz", "Device"), b ? product_name() : "POCO Pad X1");
        rowInfo(line(27), L("Çekirdek", "Kernel"), versionText());
        rowInfo(line(38), L("Sistem yuvası", "System slot"), slotLabel());
        rowInfo(line(49), L("Ekran", "Display"), to_string(p.w) + " × " + to_string(p.h));
        rowInfo(line(60), L("Kurulum", "Installation"),
                installation.valid ? string(t(installation.label(false))) : health.os + " · ARM64");
        rowInfo(line(71), L("İlk kurulum", "First install"),
                health.installDate + " · " + health.installAge);
        label(line(87), L("Bağımsız Recovery · PID 1", "Standalone Recovery · PID 1"), 17, muted);
    }
}
