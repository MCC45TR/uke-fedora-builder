// SPDX-License-Identifier: MIT
static constexpr const char *seq[] = {"\033",    "\t",      "",       "",       "\033[H", "\033[F",
                                      "\033[5~", "\033[6~", "\033[A", "\033[B", "\033[D", "\033[C"};
// Keep only the pressed key's geometry and a single printable glyph. Never
// copy the input field, terminal sequences or a history into the overlay.
struct KeyPreview {
    int id = -1;
    Rect rect{};
    char glyph[5]{};
    Clock::time_point minimum{}, expiry{};
} previewKey;
void clearKeyPreview() {
    if (previewKey.id < 0) return;
    explicit_bzero(previewKey.glyph,sizeof(previewKey.glyph));
    previewKey = {};
    dirty = true;
}
void previewDown(const Button &key, Clock::time_point now) {
    clearKeyPreview();
    if (!entryPage() || !keyboardVisible() || statusOpen || key.y < keyboardTop()) return;
    if (key.id >= FirstKey && key.id < CtrlKey && !key.put.empty() &&
        key.put.size() < sizeof(previewKey.glyph))
        memcpy(previewKey.glyph,key.put.data(),key.put.size());
    previewKey.id = key.id;
    previewKey.rect = {key.x,key.y,key.w,key.h};
    previewKey.minimum = now + milliseconds(115);
    previewKey.expiry = now + milliseconds(900);
    dirty = true;
}
void previewRelease(Clock::time_point now) {
    if (previewKey.id < 0) return;
    if (now >= previewKey.minimum) clearKeyPreview();
    else previewKey.expiry = previewKey.minimum;
}
Rect previewBounds() const {
    auto r = previewKey.rect;
    int w = min(W, u(previewKey.glyph[0] ? 66 : 104)), h = u(63);
    return {clamp(r.x+(r.w-w)/2,0,W-w),max(0,r.y-h-u(7)),w,h};
}
void drawPreview() {
    if (previewKey.id < 0) return;
    Rect key = previewKey.rect;
    auto matches = [&](const Button &b) {
        return b.id==previewKey.id && b.x==key.x && b.y==key.y && b.w==key.w && b.h==key.h;
    };
    auto pressed = find_if(buttons.begin(), buttons.end(), matches);
    if (pressed == buttons.end()) { clearKeyPreview(); return; }
    string_view title = previewKey.glyph;
    if (title.empty()) {
        switch (previewKey.id) {
        case Shift: title="Shift";break;
        case Erase: title="DEL";break;
        case Space: title=t("Space");break;
        case Caps: title="Caps";break;
        case Symbols: title=symbol?"?123":"ABC";break;
        case Layout: title=turkish?"TR":"EN";break;
        case Unlock: title=t("Enter");break;
        case CtrlKey: title="Ctrl";break;
        case AltKey: title="Alt";break;
        case SeqKey:
            for(int i=0;i<12;++i) if(seq[i]==pressed->put)
                title=terminalTitles[i];
            break;
        default: clearKeyPreview();return;
        }
    }
    // Draw last so the preview floats over the preceding row. No hit target.
    Rect pop = previewBounds();
    Color accent = previewKey.id==Unlock ? mint : blue;
    p.rounded(key,u(7),accent);
    label(key,title,19,ink,1);
    p.rounded(pop,u(15),bg);
    p.rounded(pop.pad(u(2),u(2)),u(13),accent);
    label(pop.pad(u(5),u(3)),title,previewKey.glyph[0]?38:21,ink,1);
}
static constexpr const char *terminalTitles[] = {"Esc","Tab","Ctrl","Alt","Home","End",
                                                 "PgUp","PgDn","↑","↓","←","→"};
void button(int id, string_view title, int x, int y, int w, int h, Color c, bool,
            string value = "") {
    Rect r = Rect{x + left, y, w, h}.pad(u(3), u(3));
    bool enter = id == Unlock;
    p.rounded(r, u(7), enter ? blue : id >= FirstKey ? alt : cell);
    label(r, title, 19, enter ? ink : c, 1);
    hit(r, id, std::move(value));
}
bool entryPage() const {
    return page==Terminal||page==Auth||page==EditName||page==WifiKey;
}
bool keyboardVisible() const {return hardwareKeyboard?keyboardCollapsed:!keyboardCollapsed;}
int keyboardTop() const {
    int height=page==Terminal ? min(content().h*59/100,u(356)) : min(content().h/2,u(300));
    return bottom-u(6)-(keyboardVisible()?height:0);
}
void keyboardPopup(){
    if(!entryPage())return;
    if(keyboardVisible()){
        int y=keyboardTop();
        p.rounded({left-u(5),y-u(5),W-2*left+u(10),bottom-y+u(1)},u(11),rule);
        keyboard(y);
        drawPreview();
    }
}
void keyboard(int start) {
    int W = this->W - 2 * left;
    if (page == Terminal) {
        int height = (bottom - start) / 6;
        for (int i = 0; i < 12; i++) {
            Rect r = Rect{left, start, W, height}.cell(i, 0, 12, 1).pad(u(3), u(3));
            int id = i == 2 ? CtrlKey : i == 3 ? AltKey : SeqKey;
            bool active = i == 2 ? ctrlLatch : i == 3 ? altLatch : false;
            p.rounded(r, u(7), active ? blue : cell);
            label(r, terminalTitles[i], 17, active ? ink : blue, 1);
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
        heading(L("Terminal", "Terminal"));
        bool canNetwork = terminalFd < 0;
        auto cells = [&](int i) { return content().cell(0, i+1, 1, canNetwork ? 5 : 3, u(12)); };
        card(cells(-1), RamStart, L("Rust kabuğu", "Rust shell"),
             L("Geçici dosyalar · RAM", "Temporary files · RAM"), 21);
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
            : request==OnlineUser || request==FirstUser ? L("Kullanıcı adı","Username")
            : request==FirstPass ? L("Hesap parolası","Account password")
            : request==FirstRepeat ? L("Parolayı tekrarlayın","Confirm password")
            : request==100 ? L("Tüm verileri sil ve kur","Erase all data and install")
            : request==98 ? L("SSH için parola ata","Set an SSH password")
            : request == Repair ? L("Onarım için kimliğinizi doğrulayın", "Authenticate for repair")
            : request == Decrypt ? string(t("Unlock encrypted storage"))
                                 : string(t("Administrator authentication")));
    auto a = content();
    a.h = keyboardTop() - a.y - u(8);
    if (term) {terminalDraw(a); return;}
    a = a.pad(vertical ? u(5) : a.w / 7, max(0, (a.h - u(222)) / 2));
    auto part = [&](int i) { return a.cell(0, i, 1, 4, u(7)); };
    const char *name = b ? admin(b, user) : "demo";
    if (page == WifiKey) {
        if (netSelected >= int(aps.size()))
            return;
        auto &ap = aps[netSelected];
        label(part(0), ap[1] + "   ·   " + freqBand(ap[2]) + "   ·   " + ap[4], 20, fg, 1);
    } else if (!edit && enrolling()){
        label(part(0),string("Plasma Mobile · ")+(request==FirstUser?"1/3":request==FirstPass?"2/3 · ":"3/3 · ")+firstName,19,fg,1);
    } else if (!edit && request==OnlineUser)
        label(part(0),"Plasma Mobile",19,fg,1);
    else if (!edit && request==100)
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
    bool erasePhrase=page==Auth && request==100;
    if (!edit && !enrolling() && !erasePhrase) {
        int w = r.w / 5;
        chip({r.x + r.w - w, r.y, w, r.h}, Show, Clock::now() < reveal ? t("Hide") : t("Show"));
        r.w -= w;
    }
    label(r.pad(u(15), 0),
          erasePhrase ? (len?string(pass.data(),len):L("Silme onayı · ERASE USERDATA","Erase confirmation · ERASE USERDATA"))
          : !len && page == WifiKey
              ? (error                        ? L("Parola gerekli", "Password required")
                 : aps[netSelected][6] == "1" ? L("Kayıtlı parola", "Saved password")
                 : aps[netSelected][4] == "OPEN" || aps[netSelected][4] == "OWE"
                     ? L("Parola gerekmiyor", "No password required")
                     : L("Wi-Fi parolası", "Wi-Fi password"))
          : !len && (request==FirstUser || request==OnlineUser) ? L("Kullanıcı adı","Username")
          : !len                          ? (edit ? operation==23?L("Onay için WRITE yaz","Type WRITE to confirm"):filePassword()?L("Parola · 8–128 bayt","Passphrase · 8–128 bytes"):operation==16?L("Dosya adı","File name"):L("Ad", "Name")
                                                  : string(request == Decrypt ? t("Disk passphrase") : t("Password")))
          : request==OnlineUser || request==FirstUser || (edit&&!filePassword()) || (!enrolling() && Clock::now() < reveal) ? string_view(pass.data(), len)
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
    if(!edit && enrolling()){
        chip(part(2),Unlock,request==FirstRepeat?L("Hesabı kaydet","Save account"):L("Devam","Continue"),true);
        label(part(3),error==3?L("Hesap kaydedilemedi. Başka bir ad deneyin.","Could not save account. Try another name.")
              :error==2?L("Parolalar farklı. Tekrar deneyin.","Passwords differ. Try again.")
              :request==FirstUser?"a–z · 0–9 · _ · -"
              :L("En az 12 bayt · İki nokta kullanmayın","At least 12 bytes · Avoid colons"),16,error?red:muted,1);
        return;
    }
    if(!edit && request==OnlineUser){
        chip(part(2),Unlock,L("Kaydet","Save"),true);
        label(part(3),"a–z · 0–9 · _ · -",16,error?red:muted,1);return;
    }
    if(!edit && request==100){
        chip(part(2),Unlock,L("Sil ve kur","Erase and install"),true);
        label(part(3),error?L("Onay eşleşmedi","Confirmation mismatch"):L("Geri alınamaz · Tüm kullanıcı verileri","Irreversible · All user data"),18,red,1);
        return;
    }
    if(!edit && request==98){
        chip(part(2),Unlock,L("Parola ata ve SSH’ı aç","Set password and start SSH"),true);
        label(part(3),L("En az 12 karakter · Yalnızca güvenilir ağda kullanın","At least 12 characters · Trusted Wi-Fi only"),16,error?red:muted,1);
        return;
    }
    if(page==Auth && request==FileAuth && destination==Home && login && !wait){
        chip(part(2).cell(0,0,2,1,u(8)),Unlock,string(t("Unlock")),true);
        chip(part(2).cell(1,0,2,1,u(8)),UnlockSideload,"ADB sideload");
    }else chip(part(2), Unlock,
         edit   ? operation==23?L("Verileri sil ve yaz","Overwrite data"):operation==16?L("Ara","Search"):L("Kaydet", "Save")
         : wait ? to_string(wait) + " s"
                : string(t("Unlock")),
         true);
    if (error)
        label(part(3), edit ? operation==23?L("Onay eşleşmedi","Confirmation mismatch"):filePassword()?L("Parola uzunluğunu kontrol et","Check password length"):L("Geçersiz ad", "Invalid name") : string(t("Authentication failed")),
              18, red, 1);
}
int dragControl=-1;
void moveControl(int x,bool release){
    int id=dragControl;
    if(id<0)return;
    if(release)dragControl=-1;
    if(jobLocked||backlightOff||(statusOpen&&id!=QuickLevel))return;
    for(const auto &key:buttons)if(key.id==id && key.w>0){
        tapX=clamp(x,key.x,key.x+key.w);
        if(id==Brightness || id==QuickLevel){
            int percent=clamp((tapX-key.x)*100/key.w,5,100);
            if(percent!=manualBrightness && !brightness(percent)){
                dragControl=-1;
                notice(L("Parlaklık denetimine erişilemiyor.","Brightness control unavailable."),Settings);
            }else if(release)preferences(true);
        }else press(id);
        tapX=-1;
        return;
    }
    dragControl=-1;
}
void tap(int x, int y, bool down, bool touch) {
    if (down) clearKeyPreview();
    else previewRelease(Clock::now());
    if(!down && dragControl>=0){moveControl(x,true);return;}
    if(down)dragControl=-1;
    if(colorTest>=0 && page==Home && !jobLocked && !backlightOff){
        if(touch && down){if(++colorTest>=5)colorTest=-1;dirty=true;}
        return;
    }
    if (jobLocked || backlightOff) {
        if (down) { cancelSlide(); repeat={}; sleepPanel(false); }
        return;
    }
    if(unlockStart!=Clock::time_point{})return;
    if(!down && shadeStart>=0){finishShade(x,y);return;}
    if(down && touch && statusOpen && quickOpen){
        resetShade();
        shadeStart=y;shadeX=x;shadeClosing=true;
        // Defer taps until release, including the bottom Close button.
        // A vertical swipe across a toggle or the slider cannot change it.
        for(const auto &btn:buttons)if(btn.hit(x,y)){shadeButton=btn.id;break;}
        return;
    }
    if(down && touch && !statusOpen && y<bar && page!=LockedScreen &&
       !entryPage() && overlay==Overlay::None && !languageOpen && page!=Confirm){
        resetShade();shadeStart=y;shadeX=x;return;
    }
    if (page == LockedScreen) {
        if(openingLock)return;
        if (down) {
            cancelSlide();
            gesture = y;
        } else if (gesture >= 0) {
            slideTo(y);
            gesture = -1;
            if (lockLift) {
                openingLock=lockLift>H/9;
                liftTouch=touch;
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
    if (termTouch(x,y,down)) return;
    if(down && scrollFrame!=Clock::time_point{}){resetScroll();dirty=true;return;}
    if(!down&&(heldId>=0||scrolling)){
        fileMotion(x,y);
        if(scrolling){scrollTo(y,true);return;}
        if(dragging){releaseDrag(x,y);return;}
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
            if(btn.id==Brightness||btn.id==QuickLevel||btn.id==PSlider||btn.id==3145){
                dragControl=btn.id;moveControl(x,false);return;
            }
            if (btn.id == Erase)
                repeat = Clock::now() + milliseconds(480);
            touchPress = touch;
            tapX = x;
            focus = false;
            previewDown(chosenButton,Clock::now());
            press(chosenButton.id, chosenButton.put);
            touchPress = false;
            tapX = -1;
            return;
        }
}
bool physicalShift = false;
bool powerHeld=false, volumeHeld=false, shotChord=false;
Clock::time_point powerDue{};
void powerAction() {
    powerDue={};
    if(backlightOff)sleepPanel(false);
    else if(page==LockedScreen||jobLocked)sleepPanel(true);
    else screenLock();
}
void resetChord(){
    powerHeld=volumeHeld=shotChord=false;
    powerDue={};
}
void key(int code, int value) {
    if(code==KEY_POWER || code==KEY_VOLUMEDOWN){
        bool power=code==KEY_POWER;
        if(value==2 && (power||shotChord)) return;
        if(value!=2){
            (power?powerHeld:volumeHeld)=value==1;
            if(!powerHeld && !volumeHeld && shotChord){ resetChord();return; }
            if(shotChord)return;
            if(powerHeld && volumeHeld && canCapture() && !backlightOff && !jobLocked){
                powerDue={}; shotChord=true; saveScreen(); return;
            }
            if(power){
                if(value==1){
                    if(!canCapture()||backlightOff||jobLocked)powerAction();
                    else powerDue=Clock::now()+milliseconds(400);
                }else if(powerDue!=Clock::time_point{})powerAction();
                return;
            }
        }
    }
    if(jobLocked||backlightOff)return;
    if (statusOpen) {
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
        if (ctrl && physicalShift && (code == KEY_C || code == KEY_V)) {
            termAction(code == KEY_C ? TermCopy : TermPaste); return;
        }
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
