// SPDX-License-Identifier: MIT
static constexpr const char *seq[] = {"\033",    "\t",      "",       "",       "\033[H", "\033[F",
                                      "\033[5~", "\033[6~", "\033[A", "\033[B", "\033[D", "\033[C"};
void button(int id, string_view title, int x, int y, int w, int h, Color c, bool,
            string value = "") {
    Rect r = Rect{x + left, y, w, h}.pad(u(3), u(3));
    bool enter = id == Unlock;
    p.rounded(r, u(7), enter ? blue : id >= FirstKey ? alt : cell);
    label(r, title, 19, enter ? ink : c, 1);
    hit(r, id, std::move(value));
}
void keyboard(int start) {
    int W = this->W - 2 * left;
    if (page == Terminal) {
        int height = (bottom - start) / 6;
        for (int i = 0; i < 12; i++) {
            Rect r = Rect{left, start, W, height}.cell(i, 0, 12, 1).pad(u(3), u(3));
            int id = i == 2 ? CtrlKey : i == 3 ? AltKey : SeqKey;
            const char *titles[] = {"Esc",  "Tab",  "Ctrl", "Alt", "Home", "End",
                                    "PgUp", "PgDn", "↑",    "↓",   "←",    "→"};
            bool active = i == 2 ? ctrlLatch : i == 3 ? altLatch : false;
            p.rounded(r, u(7), active ? blue : cell);
            label(r, titles[i], 17, active ? ink : blue, 1);
            hit(r, id, seq[i]);
        }
        start += height;
    }
    int h = (bottom - start) / 5, k = FirstKey;
    bool upper = caps != shift;
    array<string_view, 4> lines;
    if (symbol)
        lines = {"1234567890", "!@#$%^&*()", "-_=+[]{}<>", "/\\|:;.,?~`'\""};
    else if (turkish)
        lines =
            upper ? array<string_view, 4>{"1234567890", "QWERTYUIOPĞÜ", "ASDFGHJKLŞİ", "ZXCVBNMÖÇ"}
                  : array<string_view, 4>{"1234567890", "qwertyuıopğü", "asdfghjklşi", "zxcvbnmöç"};
    else
        lines = upper ? array<string_view, 4>{"1234567890", "QWERTYUIOP", "ASDFGHJKL", "ZXCVBNM"}
                      : array<string_view, 4>{"1234567890", "qwertyuiop", "asdfghjkl", "zxcvbnm"};
    for (int i = 0; i < 4; i++) {
        auto s = lines[i];
        int n = 0;
        for (auto v = s; !v.empty(); n++)
            Panel::next(v);
        int side = i == 3 ? W / 9 : 0;
        int y = start + i * h;
        if (side) {
            button(Shift, "Shift", 0, y, side, h, shift ? blue : fg, true);
            button(Erase, "DEL", W - side, y, side, h, fg, true);
        }
        for (int j = 0; j < n; j++) {
            auto before = s;
            Panel::next(s);
            string ch(before.substr(0, before.size() - s.size()));
            int x = side + j * (W - 2 * side) / n;
            button(k++, ch, x, y, side + (j + 1) * (W - 2 * side) / n - x, h, fg, true, ch);
        }
    }
    int y = start + 4 * h, a = W / 7;
    if (page == Terminal) {
        int d = W / 10;
        button(Symbols, symbol ? "ABC" : "?123", 0, y, d, h, blue, true);
        button(Layout, turkish ? "TR" : "EN", d, y, d, h, blue, true);
        button(k++, "/", 2 * d, y, d, h, fg, true, "/");
        button(Space, t("Space"), 3 * d, y, 3 * d, h, fg, true);
        button(k++, ".", 6 * d, y, d, h, fg, true, ".");
        button(k++, "-", 7 * d, y, d, h, fg, true, "-");
        button(k++, "|", 8 * d, y, d, h, fg, true, "|");
        button(Unlock, "Enter", 9 * d, y, W - 9 * d, h, blue, true);
        return;
    }
    button(Symbols, symbol ? "ABC" : "?123", 0, y, a, h, blue, true);
    button(Layout, turkish ? "TR" : "EN", a, y, a, h, blue, true);
    button(Caps, "Caps", 2 * a, y, a, h, caps ? blue : fg, true);
    button(Space, t("Space"), 3 * a, y, 2 * a, h, fg, true);
    button(Unlock, t("Enter"), 5 * a, y, W - 5 * a, h, blue, true);
}

void inputDraw() {
    if (page == Chroot) {
        heading(L("CHROOT seçenekleri", "CHROOT options"));
        bool canNetwork = terminalFd < 0;
        auto cells = [&](int i) { return content().cell(0, i, 1, canNetwork ? 4 : 2, u(12)); };
        card(cells(0), RepairReview, L("CHROOT · Sistem onarımı", "CHROOT · Repair system"),
             L("Fedora · Okuma ve yazma", "Fedora · Read and write"), artwork::chroot, true);
        card(cells(1), ChrootStart, L("Salt okunur inceleme", "Read-only inspection"),
             "/system · ls, stat, cat", artwork::inspection);
        if (canNetwork)
            card(cells(2), OpenDnf, L("CHROOT · DNF ile kurtarma", "CHROOT · DNF recovery"),
                 L("Denetle, güncelle veya onar", "Check, upgrade or repair"), artwork::dnf);
        if (canNetwork)
            card(cells(3), 550, L("Kurtarma sihirbazı", "Recovery wizard"), "RPM · DNF · vmlinuz",
                 artwork::wizard);
        return;
    }
    if (page == RepairWarning) {
        heading(L("Sistem onarımı", "Repair system"));
        card(band(1, 24), 0, "Fedora   ·   /system",
             L("CHROOT · Yönetici · Yazılabilir", "CHROOT · Administrator · Writable"),
             artwork::chroot);
        paragraphs(band(28, 30),
                   L("Değişiklikler diske kaydedilir. Yanlış bir komut Fedora’nın "
                     "açılmasını "
                     "engelleyebilir. Çıkmak için exit yazın.",
                     "Changes are saved to disk. An incorrect command can prevent "
                     "Fedora from "
                     "starting. Type exit to leave."),
                   19, red);
        label(band(58, 13),
              L("Devam etmek için ekrana dokunun ve parolanızı girin.",
                "Use the touchscreen and enter your password."),
              17, muted, 1);
        chip(band(76, 17).cell(0, 0, 2, 1, u(12)), Back, L("Vazgeç", "Cancel"));
        chip(band(76, 17).cell(1, 0, 2, 1, u(12)), RepairStart, L("Onarımı başlat", "Start repair"),
             true);
        return;
    }
    bool term = page == Terminal, edit = page == EditName;
    heading(page == WifiKey     ? L("Wi-Fi bağlantısı", "Join Wi-Fi")
            : term              ? string(t("System terminal"))
            : edit              ? editTitle()
            : request==100 ? L("Tüm verileri sil ve kur","Erase all data and install")
            : request==98 ? L("SSH için parola ata","Set an SSH password")
            : request == Repair ? L("Onarım için kimliğinizi doğrulayın", "Authenticate for repair")
            : request == Decrypt ? string(t("Unlock encrypted storage"))
                                 : string(t("Administrator authentication")));
    auto a = content();
    int kh = hardwareKeyboard ? 0 : min(a.h * (term ? 59 : 50) / 100, u(term ? 356 : 300));
    int start = bottom - kh - u(6);
    a.h = start - a.y - u(8);
    if (!hardwareKeyboard)
        keyboard(start);
    if (term) {
        int h = min(a.h / 4, u(47));
        if (request == Repair)
            label({a.x, a.y, a.w, h},
                  L("CHROOT   ·   root   ·   Yazılabilir", "CHROOT   ·   root   ·   Writable"), 18,
                  red);
        else if (request == Jail)
            label({a.x, a.y, a.w, h}, L("CHROOT   ·   Salt okunur", "CHROOT   ·   Read only"), 18,
                  mint);
        else {
            label({a.x, a.y, a.w / 2, h}, "Recovery   ·   Bash", 18, mint);
            chip({a.x + a.w - u(166), a.y, u(166), h}, ChrootPage, "CHROOT");
        }
        a.y += h + u(8);
        a.h -= h + u(8);
        panel(a, 0x101113);
        a = a.pad(u(17), u(10));
        int step = u(25);
        size_t first = lines.size() - min(lines.size(), size_t(max(1, a.h / step)));
        for (size_t i = first; i < lines.size(); ++i)
            label({a.x, a.y + int(i - first) * step, a.w, step}, lines[i], 18, 0xe9edf6);
        return;
    }
    a = a.pad(vertical ? u(5) : a.w / 7, max(0, (a.h - u(222)) / 2));
    auto part = [&](int i) { return a.cell(0, i, 1, 4, u(7)); };
    const char *name = b ? admin(b, user) : "demo";
    if (page == WifiKey) {
        if (netSelected >= int(aps.size()))
            return;
        auto &ap = aps[netSelected];
        label(part(0), ap[1] + "   ·   " + freqBand(ap[2]) + "   ·   " + ap[4], 20, fg, 1);
    } else if (!edit && request==100)
        label(part(0),L("Onay için yazın · ERASE USERDATA","Type to confirm · ERASE USERDATA"),19,red,1);
    else if (!edit && request==98)
        label(part(0), L("recovery · Yalnızca RAM · 5 dakika","recovery · RAM only · 5 minutes"),18,mint,1);
    else if (edit)
        label(part(0), operation==23?reviewRange:filePassword()?chosen.name:folder, 18, muted);
    else
        chip(part(0), request == Decrypt ? 0 : User,
             request == Decrypt ? t("LUKS2   ·   Read only")
             : name             ? string_view(name)
                                : t("No eligible administrator"));
    string mask;
    for (size_t i = 0; i < len; i++)
        if ((pass[i] & 192) != 128)
            mask += "•";
    Rect r = part(1);
    panel(r, alt);
    if (!edit) {
        int w = r.w / 5;
        chip({r.x + r.w - w, r.y, w, r.h}, Show, Clock::now() < reveal ? t("Hide") : t("Show"));
        r.w -= w;
    }
    label(r.pad(u(15), 0),
          !len && page == WifiKey
              ? (error                        ? L("Parola gerekli", "Password required")
                 : aps[netSelected][6] == "1" ? L("Kayıtlı parola", "Saved password")
                 : aps[netSelected][4] == "OPEN" || aps[netSelected][4] == "OWE"
                     ? L("Parola gerekmiyor", "No password required")
                     : L("Wi-Fi parolası", "Wi-Fi password"))
          : !len                          ? (edit ? operation==23?L("Onay için WRITE yaz","Type WRITE to confirm"):filePassword()?L("Parola · 8–128 bayt","Passphrase · 8–128 bytes"):operation==16?L("Dosya adı","File name"):L("Ad", "Name")
                                                  : string(request == Decrypt ? t("Disk passphrase") : t("Password")))
          : (edit&&!filePassword()) || Clock::now() < reveal ? string_view(pass.data(), len)
                                          : string_view(mask),
          20, len ? fg : muted);
    if (page == WifiKey) {
        if(guest()) label(part(2),L("Yalnızca RAM","RAM only"),17,muted,1);
        else chip(part(2), NetSave,
             netSave ? L("Ağı kaydet   ·   Açık", "Save network   ·   On")
                     : L("Ağı kaydet   ·   Kapalı", "Save network   ·   Off"),
             netSave);
        chip(part(3), Unlock, L("Bağlan", "Connect"), true);
        return;
    }
    if(!edit && request==100){
        chip(part(2),Unlock,L("Sil ve kur","Erase and install"),true);
        label(part(3),error?L("Onay eşleşmedi","Confirmation mismatch"):L("Geri alınamaz · Etkin yuva","Irreversible · Active slot"),18,red,1);
        return;
    }
    if(!edit && request==98){
        chip(part(2),Unlock,L("Parola ata ve SSH’ı aç","Set password and start SSH"),true);
        label(part(3),L("En az 12 karakter · Yalnızca güvenilir ağda kullanın","At least 12 characters · Trusted Wi-Fi only"),16,error?red:muted,1);
        return;
    }
    chip(part(2), Unlock,
         edit   ? operation==23?L("Verileri sil ve yaz","Overwrite data"):operation==16?L("Ara","Search"):L("Kaydet", "Save")
         : wait ? to_string(wait) + " s"
                : string(t("Unlock")),
         true);
    if (error)
        label(part(3), edit ? operation==23?L("Onay eşleşmedi","Confirmation mismatch"):filePassword()?L("Parola uzunluğunu kontrol et","Check password length"):L("Geçersiz ad", "Invalid name") : string(t("Authentication failed")),
              18, red, 1);
}
void tap(int x, int y, bool down, bool touch) {
    if(colorTest>=0 && page==Home && !jobLocked && !backlightOff){
        if(touch && down){if(++colorTest>=5)colorTest=-1;dirty=true;}
        return;
    }
    if (jobLocked || backlightOff) {
        if (down) { cancelSlide(); repeat={}; sleepPanel(false); }
        return;
    }
    if (page == LockedScreen) {
        if (down) {
            cancelSlide();
            gesture = y;
        } else if (gesture >= 0) {
            slideTo(y);
            gesture = -1;
            if (lockLift > H / 9) {
                cancelSlide();
                wake(touch);
            } else if (lockLift) {
                returnLift = lockLift;
                returnStart = lockFrame = Clock::now();
            }
        }
        return;
    }
    if(page==Manager && overlay!=Overlay::None && down &&
       (x<floating.x||x>=floating.x+floating.w||y<floating.y||y>=floating.y+floating.h)){
        closeMenu();return;
    }
    if(!down&&heldId>=0){
        fileMotion(x,y);
        int id=heldId;
        heldUntil={};heldId=-1;
        if(id>=0&&page==Manager&&!statusOpen&&overlay==Overlay::None){
            touchPress=touch;press(id);touchPress=false;
        }
        return;
    }
    if (!down) {
        repeat = {};
        return;
    }
    for (auto &btn : buttons)
        if (btn.hit(x, y)) {
            Button chosenButton = btn;
            if (touch) {
                touched = true;
                if (b)
                    action(b, 50, nullptr, nullptr);
            }
            if(page==Manager&&overlay==Overlay::None&&!statusOpen){
                holdX=x;holdY=y;
                if(btn.id>=EntryFirst && btn.id<EntryFirst+12){
                    heldId=btn.id;heldUntil=Clock::now()+milliseconds(480);dirty=true;return;
                }
            }
            if (btn.id == Erase)
                repeat = Clock::now() + milliseconds(480);
            touchPress = touch;
            tapX = x;
            focus = false;
            press(chosenButton.id, chosenButton.put);
            touchPress = false;
            tapX = -1;
            return;
        }
}
bool physicalShift = false;
void key(int code, int value) {
    static Clock::time_point power{};
    if (jobLocked || backlightOff || (jobRunning() && code == KEY_POWER)) {
        if (code == KEY_POWER && value == 1) {
            if (jobRunning())
                screenLock();
            sleepPanel(!backlightOff);
        }
        return;
    }

    if (statusOpen) {
        power = {};
        if (value == 1) {
            if (code == KEY_ESC || code == KEY_BACK || code == KEY_ENTER || code == KEY_POWER)
                press(Back);
            if (code == KEY_PAGEUP || code == KEY_LEFT || code == KEY_UP || code == KEY_VOLUMEUP)
                press(StatusPrevious);
            if (code == KEY_PAGEDOWN || code == KEY_RIGHT || code == KEY_DOWN ||
                code == KEY_VOLUMEDOWN)
                press(StatusNext);
        }
        return;
    }
    if (code == KEY_LEFTALT || code == KEY_RIGHTALT) {
        physicalAlt = value;
        return;
    }
    if (page == LockedScreen && value == 1 && code == KEY_ENTER) {
        wake(false);
        return;
    }
    if (page == Terminal && value) {
        int codes[] = {KEY_ESC,    KEY_TAB,      0,      0,        KEY_HOME, KEY_END,
                       KEY_PAGEUP, KEY_PAGEDOWN, KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT};
        for (int i = 0; i < 12; i++)
            if (code && code == codes[i]) {
                type(seq[i]);
                return;
            }
        if (code == KEY_DELETE) {
            type("\033[3~");
            return;
        }
    }
    if (code == KEY_LEFTCTRL || code == KEY_RIGHTCTRL) {
        ctrl = value;
        return;
    }
    if (code == KEY_POWER) {
        if (value == 1)
            power = Clock::now();
        if (value || power == Clock::time_point{})
            return;
        code = Clock::now() - power >= milliseconds(750) ? KEY_ESC : KEY_ENTER;
        power = {};
        value = 1;
        if (page == LockedScreen) {
            wake(false);
            return;
        }
        if ((page == Auth || page == WifiKey || page == EditName || page == Terminal) &&
            code == KEY_ENTER) {
            if (selection < int(buttons.size())) {
                auto current = buttons[selection];
                press(current.id, current.put);
            }
            return;
        }
    }
    if (code == KEY_LEFTSHIFT || code == KEY_RIGHTSHIFT) {
        physicalShift = value;
        return;
    }
    if (!value || buttons.empty() || (value == 2 && code != KEY_BACKSPACE))
        return;
    if (code == KEY_ESC)
        press(Back);
    else if (code == KEY_UP || code == KEY_VOLUMEUP || code == KEY_DOWN || code == KEY_VOLUMEDOWN ||
             code == KEY_TAB) {
        focus = true;
        selection = (selection + int(buttons.size()) +
                     ((code == KEY_UP || code == KEY_VOLUMEUP) ? -1 : 1)) %
                    int(buttons.size());
        dirty = true;
    } else if (code == KEY_ENTER || code == KEY_KPENTER) {
        if (page == Auth || page == WifiKey || page == EditName || page == Terminal)
            press(Unlock);
        else if (selection < int(buttons.size())) {
            auto current = buttons[selection];
            press(current.id, current.put);
        }
    } else if (page == Auth || page == WifiKey || page == EditName || page == Terminal) {
        if (code == KEY_BACKSPACE)
            press(Erase);
        if (code == KEY_SPACE)
            press(Space);
        if (code == KEY_CAPSLOCK)
            press(Caps);
        auto group = [&](int base, string_view low, string_view high) {
            int i = code - base;
            if (i < 0 || i >= int(low.size()))
                return;
            bool upper = physicalShift ^ (caps && low[i] >= 'a' && low[i] <= 'z');
            append((upper ? high : low).substr(i, 1));
        };
        group(KEY_1, "1234567890-=", "!@#$%^&*()_+");
        group(KEY_Q, "qwertyuiop[]", "QWERTYUIOP{}");
        group(KEY_A, "asdfghjkl;'`", "ASDFGHJKL:\"~");
        group(KEY_Z, "zxcvbnm,./", "ZXCVBNM<>?");
        group(KEY_BACKSLASH, "\\", "|");
    }
}
